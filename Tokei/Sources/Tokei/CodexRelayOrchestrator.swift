import Foundation
import TokeiCore

/// Codex 多账号无人值守自动接力编排器。
/// 负责持久化、按需低频巡检、会话日志变化监听、防休眠、安全切号串联与系统通知。
@MainActor
final class CodexRelayOrchestrator: ObservableObject {
    static let shared = CodexRelayOrchestrator()

    @Published private(set) var relayJob: CodexRelayJob?
    @Published private(set) var pendingSingleSwitches: [CodexSingleSwitchBinding] = []
    @Published var feedbackText: String?
    @Published var errorText: String?

    var onUsageRefreshNeeded: (() -> Void)?

    private var timer: Timer?
    private var sessionsWatcher: FSEventWatcher?
    private var watcherDebounce: DispatchWorkItem?
    private var sleepActivity: NSObjectProtocol?
    private var latestCodexReport: CodexReport?
    private var tickInFlight = false
    private var switchTask: Task<Void, Never>?
    private var feedbackClearTask: Task<Void, Never>?
    private var started = false

    private let stateURL = TokeiPaths.codexRelayStateFile()
    private let codexHome = TokeiPaths.codexHomeDir()

    private init() {
        if !RenderMode.offscreen {
            let loaded = CodexRelayStateStore.load(from: stateURL)
            self.relayJob = loaded.relayJob
            self.pendingSingleSwitches = loaded.pendingSingleSwitches
        }
    }

    // MARK: - 生命周期

    func start() {
        guard !RenderMode.offscreen, !started else { return }
        started = true
        let loaded = CodexRelayStateStore.load(from: stateURL)
        relayJob = loaded.relayJob
        pendingSingleSwitches = loaded.pendingSingleSwitches

        // 若上次退出或崩溃时停在切号中，安全降级回等待空闲态，避免永久卡死。
        if var job = relayJob, job.phase == .switching {
            job.phase = .waitingIdle
            job.switchStep = 0
            job.updatedAt = Int(Date().timeIntervalSince1970)
            relayJob = job
            persist()
        }

        syncMonitoringResources()
        Task { await tickIfNeeded() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        watcherDebounce?.cancel()
        watcherDebounce = nil
        sessionsWatcher?.stop()
        sessionsWatcher = nil
        switchTask?.cancel()
        switchTask = nil
        endKeepAwake()
        started = false
    }

    func observeCodex(_ codex: CodexReport) {
        guard !RenderMode.offscreen else { return }
        latestCodexReport = codex
        guard hasWork else { return }
        syncMonitoringResources()
        Task { await tickIfNeeded() }
    }

    private var hasWork: Bool {
        (relayJob?.phase.isActive == true) || !pendingSingleSwitches.isEmpty
    }

    // MARK: - 用户操作

    func startRelay(
        thread: CodexLocalThread,
        firstTriggerEpoch: Int?,
        firstAccountId: String?,
        prompt: String,
        participantAccountIds: [String],
        triggerMode: CodexRelayTriggerMode,
        maxRounds: Int,
        keepAwake: Bool
    ) {
        let now = Int(Date().timeIntervalSince1970)
        let accounts = currentAccountReadings()
        let eligibleIds = Set(
            accounts.filter { ($0.hasSavedSlice || $0.isSignedIn) && !$0.loginExpired }
                .map { $0.accountId.lowercased() }
        )
        let uniqueParticipants = Array(Set(participantAccountIds.map { $0.lowercased() }).intersection(eligibleIds)).sorted { a, b in
            let na = accounts.first { $0.accountId == a }?.number ?? 99
            let nb = accounts.first { $0.accountId == b }?.number ?? 99
            return na < nb
        }
        guard uniqueParticipants.count >= 2 else {
            errorText = L("循环接力至少需要选择 2 个已保存登录状态且未过期的账号")
            feedbackText = nil
            return
        }

        switchTask?.cancel()
        switchTask = nil
        if let old = relayJob, let oldAutoId = old.scheduledAutomationId {
            try? CodexResumeAutomation.cancel(id: oldAutoId, codexHome: codexHome)
        }

        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalPrompt = cleanPrompt.isEmpty ? CodexResumeAutomation.defaultMessage : cleanPrompt
        let obs = CodexThreadObserver.observeThread(threadId: thread.id, codexHome: codexHome)
        // 只记录当前已知最后事件时间戳，避免人为抬高基线漏掉刚启动的回合或同秒事件。
        let baselineMs = obs.lastEventTimestampMs

        let jobId = UUID().uuidString.lowercased()
        let autoId = "\(CodexResumeAutomation.relayManagedIdPrefix)\(String(jobId.prefix(16)))"
        let activeId = CodexAuthSwitcher.inspectCurrentAuth(codexHome: codexHome)?.accountId

        var job = CodexRelayJob(
            id: jobId,
            threadId: thread.id,
            threadTitle: thread.title,
            prompt: finalPrompt,
            participantAccountIds: uniqueParticipants,
            triggerMode: triggerMode,
            maxRounds: maxRounds,
            keepAwake: keepAwake,
            phase: .waitingQuota,
            completedRounds: 0,
            currentAccountId: activeId,
            nextAccountId: nil,
            nextActionAt: nil,
            scheduledAutomationId: autoId,
            roundBaselineTimestampMs: baselineMs,
            roundStartedAt: nil,
            switchStep: 0,
            consecutiveFailures: 0,
            statusReason: nil,
            createdAt: now,
            updatedAt: now
        )

        if let firstTriggerEpoch {
            let targetEpoch = max(firstTriggerEpoch, CodexResumeAutomation.nextWholeMinuteEpoch(after: now, minimumLeadSeconds: 20))
            let targetAcct = firstAccountId?.lowercased() ?? activeId
            let hm = CodexResumeAutomation.hourMinute(forEpoch: targetEpoch)
            do {
                try CodexResumeAutomation.schedule(
                    threadId: thread.id,
                    threadTitle: thread.title,
                    hour: hm.hour,
                    minute: hm.minute,
                    message: finalPrompt,
                    codexHome: codexHome,
                    nowMs: Int64(now) * 1000,
                    managedId: autoId
                )
            } catch {
                errorText = error.localizedDescription
                feedbackText = nil
                return
            }
            job.phase = .scheduled
            job.currentAccountId = targetAcct
            job.nextAccountId = job.otherParticipantAccountId(excluding: targetAcct)
            job.nextActionAt = targetEpoch
            showFeedback(L("已开启多账号自动接力 · 首轮 %@", hm.hhmm))
        } else {
            // 如果当前对话已经在跑，直接进入盯梢态，绝不强行切号打断。
            if obs.state == .running {
                job.phase = .running
                job.currentAccountId = activeId
                job.nextAccountId = job.otherParticipantAccountId(excluding: activeId)
                job.roundStartedAt = now
                showFeedback(L("已开启自动接力 · 正在盯梢当前运行回合"))
            } else {
                let choice = CodexRelayPlanner.selectNextAccount(
                    participants: uniqueParticipants,
                    accounts: accounts,
                    excluding: nil,
                    now: now
                )
                switch choice {
                case .readyNow(let acctId):
                    if acctId == activeId {
                        let nextEpoch = CodexResumeAutomation.nextWholeMinuteEpoch(after: now, minimumLeadSeconds: 20)
                        let hm = CodexResumeAutomation.hourMinute(forEpoch: nextEpoch)
                        do {
                            try CodexResumeAutomation.schedule(
                                threadId: thread.id,
                                threadTitle: thread.title,
                                hour: hm.hour,
                                minute: hm.minute,
                                message: finalPrompt,
                                codexHome: codexHome,
                                nowMs: Int64(now) * 1000,
                                managedId: autoId
                            )
                        } catch {
                            errorText = error.localizedDescription
                            feedbackText = nil
                            return
                        }
                        job.phase = .scheduled
                        job.currentAccountId = acctId
                        job.nextAccountId = job.otherParticipantAccountId(excluding: acctId)
                        job.nextActionAt = nextEpoch
                        showFeedback(L("已开启自动接力 · 预计 %@ 启动", hm.hhmm))
                    } else {
                        job.phase = .waitingIdle
                        job.nextAccountId = acctId
                        job.nextActionAt = now
                        showFeedback(L("已开启自动接力 · 正在准备切号启动"))
                    }
                case .waitUntil(let acctId, let triggerEpoch):
                    job.phase = .waitingQuota
                    job.nextAccountId = acctId
                    job.nextActionAt = triggerEpoch
                    let hm = CodexResumeAutomation.hourMinute(forEpoch: triggerEpoch)
                    showFeedback(L("已开启自动接力 · 等待 %@ 恢复后启动", hm.hhmm))
                case .unavailable(let reason):
                    errorText = reason
                    feedbackText = nil
                    return
                }
            }
        }

        errorText = nil
        relayJob = job
        persist()
        syncMonitoringResources()
        let scheduledNeedsImmediateSwitch = job.phase == .scheduled && job.currentAccountId != nil && job.currentAccountId != activeId
        if job.phase == .waitingIdle || job.phase == .waitingQuota || scheduledNeedsImmediateSwitch {
            Task { await tickIfNeeded() }
        }
    }

    func updateRelay(
        prompt: String,
        triggerMode: CodexRelayTriggerMode,
        maxRounds: Int,
        keepAwake: Bool
    ) {
        guard var job = relayJob else { return }
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = trimmed.isEmpty ? CodexResumeAutomation.defaultMessage : trimmed
        job.prompt = cleanPrompt
        job.triggerMode = triggerMode
        job.maxRounds = maxRounds == 0 ? 0 : max(1, min(50, maxRounds))
        job.keepAwake = keepAwake
        job.updatedAt = Int(Date().timeIntervalSince1970)

        if job.phase == .scheduled, let autoId = job.scheduledAutomationId, let epoch = job.nextActionAt {
            let hm = CodexResumeAutomation.hourMinute(forEpoch: epoch)
            do {
                _ = try CodexResumeAutomation.update(
                    id: autoId,
                    hour: hm.hour,
                    minute: hm.minute,
                    message: cleanPrompt,
                    codexHome: codexHome
                )
            } catch {
                errorText = error.localizedDescription
                feedbackText = nil
                return
            }
        }

        relayJob = job
        persist()
        syncMonitoringResources()
        errorText = nil
        showFeedback(L("已更新循环接力设置"))
    }

    func togglePause() {
        guard var job = relayJob else { return }
        let now = Int(Date().timeIntervalSince1970)
        if job.phase == .paused {
            let obs = CodexThreadObserver.observeThread(threadId: job.threadId, codexHome: codexHome)
            if obs.state == .running {
                job.phase = .running
                job.currentAccountId = CodexAuthSwitcher.inspectCurrentAuth(codexHome: codexHome)?.accountId ?? job.currentAccountId
            } else {
                job.phase = .waitingQuota
            }
            job.statusReason = nil
            job.consecutiveFailures = 0
            job.updatedAt = now
            relayJob = job
            persist()
            syncMonitoringResources()
            showFeedback(L("已恢复自动接力盯梢"))
            Task { await tickIfNeeded() }
        } else if job.phase.isActive {
            switchTask?.cancel()
            switchTask = nil
            if let autoId = job.scheduledAutomationId {
                try? CodexResumeAutomation.cancel(id: autoId, codexHome: codexHome)
            }
            job.phase = .paused
            job.switchStep = 0
            job.statusReason = L("已手动暂停，不会自动切号。")
            job.updatedAt = now
            relayJob = job
            persist()
            syncMonitoringResources()
            showFeedback(L("已暂停自动接力"))
        }
    }

    func cancelRelay() {
        switchTask?.cancel()
        switchTask = nil
        if let autoId = relayJob?.scheduledAutomationId {
            try? CodexResumeAutomation.cancel(id: autoId, codexHome: codexHome)
        }
        relayJob = nil
        errorText = nil
        persist()
        syncMonitoringResources()
        showFeedback(L("已取消多账号自动接力"))
    }

    func dismissFinishedRelay() {
        guard let job = relayJob, !job.phase.isActive else { return }
        relayJob = nil
        persist()
        syncMonitoringResources()
    }

    // MARK: - 单次续跑绑定（选未登录账号时到点前自动切号）

    func registerSingleSwitchBinding(
        automationId: String,
        targetAccountId: String,
        targetNumber: Int,
        targetEpoch: Int
    ) {
        let now = Int(Date().timeIntervalSince1970)
        pendingSingleSwitches.removeAll { $0.automationId == automationId }
        pendingSingleSwitches.append(CodexSingleSwitchBinding(
            automationId: automationId,
            targetAccountId: targetAccountId,
            targetNumber: targetNumber,
            targetEpoch: targetEpoch,
            createdAt: now
        ))
        persist()
        syncMonitoringResources()
    }

    func removeSingleSwitchBinding(automationId: String) {
        let before = pendingSingleSwitches.count
        pendingSingleSwitches.removeAll { $0.automationId == automationId }
        if pendingSingleSwitches.count != before {
            persist()
            syncMonitoringResources()
        }
    }

    func singleSwitchBinding(for automationId: String) -> CodexSingleSwitchBinding? {
        pendingSingleSwitches.first { $0.automationId == automationId }
    }

    // MARK: - 定时巡检与执行

    func tickIfNeeded() async {
        guard !RenderMode.offscreen, !tickInFlight, hasWork else { return }
        tickInFlight = true
        defer { tickInFlight = false }

        let now = Int(Date().timeIntervalSince1970)
        let activeId = CodexAuthSwitcher.inspectCurrentAuth(codexHome: codexHome)?.accountId

        // 1. 处理单次续跑的未登录账号自动切号绑定；若本拍触发了切号，立即返回交由下一拍重读最新 activeId/now。
        let didSwitchSingle = await processSingleSwitchBindings(activeAccountId: activeId, now: now)
        if didSwitchSingle {
            syncMonitoringResources()
            return
        }

        // 2. 处理循环接力状态机
        guard let job = relayJob, job.phase.isActive else {
            syncMonitoringResources()
            return
        }
        guard job.phase != .switching, !CodexAccountSync.shared.isBusy else { return }

        let latestNow = Int(Date().timeIntervalSince1970)
        let latestActiveId = CodexAuthSwitcher.inspectCurrentAuth(codexHome: codexHome)?.accountId
        let home = codexHome
        let threadId = job.threadId
        let envProbe = await Task.detached(priority: .utility) { () -> (CodexThreadObservation, Bool, Bool, Bool) in
            let obs = CodexThreadObserver.observeThread(threadId: threadId, codexHome: home)
            let otherBusy = CodexThreadObserver.hasOtherRunningThreads(excluding: threadId, codexHome: home, now: latestNow)
            let cliCount = CodexAccountSync.runningStandaloneCLICount()
            let cliBusy = (cliCount == nil) || ((cliCount ?? 0) > 0)
            let desktopRunning = CodexAccountSync.codexDesktopProcessesRunning()
            return (obs, otherBusy, cliBusy, desktopRunning)
        }.value

        // await 期间可能被用户暂停、取消或启动手动切号，重读最新状态。
        guard let latestJob = relayJob, latestJob.id == job.id, latestJob.phase == job.phase else { return }
        guard !CodexAccountSync.shared.isBusy else { return }
        let accounts = currentAccountReadings()
        let decision = CodexRelayPlanner.evaluateTick(
            job: latestJob,
            observation: envProbe.0,
            otherThreadsBusy: envProbe.1,
            standaloneCLIBusy: envProbe.2,
            desktopRunning: envProbe.3,
            accounts: accounts,
            activeAccountId: latestActiveId,
            now: latestNow
        )

        if decision.job != latestJob {
            relayJob = decision.job
            persist()
            syncMonitoringResources()
        }

        for effect in decision.effects {
            executeEffect(effect, jobId: latestJob.id)
        }
    }

    private func processSingleSwitchBindings(activeAccountId: String?, now: Int) async -> Bool {
        guard !pendingSingleSwitches.isEmpty else { return false }
        let activeTasks = CodexResumeAutomation.listActiveTasks(codexHome: codexHome)
        let activeIds = Set(activeTasks.map(\.id))

        let originalCount = pendingSingleSwitches.count
        pendingSingleSwitches.removeAll { binding in
            !activeIds.contains(binding.automationId) || now > binding.targetEpoch + 600
        }
        if pendingSingleSwitches.count != originalCount {
            persist()
            syncMonitoringResources()
        }

        guard let due = pendingSingleSwitches.first(where: { now >= $0.targetEpoch - CodexRelayPlanner.switchLeadSeconds }) else {
            return false
        }
        if activeAccountId == due.targetAccountId {
            removeSingleSwitchBinding(automationId: due.automationId)
            return false
        }
        guard relayJob?.phase != .switching, !CodexAccountSync.shared.isBusy else { return false }

        let home = codexHome
        let busy = await Task.detached(priority: .utility) { () -> Bool in
            let other = CodexThreadObserver.hasOtherRunningThreads(excluding: nil, codexHome: home, now: now)
            let cliCount = CodexAccountSync.runningStandaloneCLICount()
            return other || cliCount == nil || (cliCount ?? 0) > 0
        }.value
        guard !busy else { return false }

        let target = CodexSwitchTarget(number: due.targetNumber, accountId: due.targetAccountId, email: nil)
        let outcome = await CodexAccountSync.shared.performAutomatedSwitch(
            to: target,
            forceOpenDesktop: true,
            onCompleted: { [weak self] in
                self?.onUsageRefreshNeeded?()
            }
        )

        switch outcome {
        case .switched, .alreadyTarget:
            // 切号完成后重核该绑定是否仍存在且未被用户改时间，防止把取消的任务写活或覆盖新时间。
            guard let currentBinding = pendingSingleSwitches.first(where: { $0.automationId == due.automationId }),
                  currentBinding.targetEpoch == due.targetEpoch else {
                return true
            }
            let afterNow = Int(Date().timeIntervalSince1970)
            let safeEpoch = max(due.targetEpoch, CodexResumeAutomation.nextWholeMinuteEpoch(after: afterNow, minimumLeadSeconds: 20))
            let hm = CodexResumeAutomation.hourMinute(forEpoch: safeEpoch)
            do {
                _ = try CodexResumeAutomation.update(
                    id: due.automationId,
                    hour: hm.hour,
                    minute: hm.minute,
                    codexHome: codexHome
                )
                removeSingleSwitchBinding(automationId: due.automationId)
                WakeRuntimeSupport.notify(
                    identifier: "tokei-single-switch-\(due.automationId)",
                    title: L("已自动切换 Codex 账号"),
                    body: L("已切至账号 %@，将于 %@ 自动继续你的定时续跑任务。", "\(due.targetNumber)", hm.hhmm)
                )
            } catch {
                removeSingleSwitchBinding(automationId: due.automationId)
            }
            return true
        case .failed(let msg):
            if msg.contains("尚未保存") || msg.contains("钥匙串") || msg.contains("第三方服务") {
                removeSingleSwitchBinding(automationId: due.automationId)
                WakeRuntimeSupport.notify(
                    identifier: "tokei-single-switch-err-\(due.automationId)",
                    title: L("自动切号未执行"),
                    body: msg
                )
            }
            return false
        case .busy, .blockedCLI:
            return false
        }
    }

    private func executeEffect(_ effect: CodexRelayEffect, jobId: String) {
        switch effect {
        case .scheduleAutomation(let automationId, let threadId, let threadTitle, let triggerEpoch, let prompt):
            let hm = CodexResumeAutomation.hourMinute(forEpoch: triggerEpoch)
            do {
                try CodexResumeAutomation.schedule(
                    threadId: threadId,
                    threadTitle: threadTitle,
                    hour: hm.hour,
                    minute: hm.minute,
                    message: prompt,
                    codexHome: codexHome,
                    nowMs: Int64(Date().timeIntervalSince1970 * 1000),
                    managedId: automationId
                )
            } catch {
                errorText = error.localizedDescription
            }

        case .cancelAutomation(let automationId):
            try? CodexResumeAutomation.cancel(id: automationId, codexHome: codexHome)

        case .requestQuotaRefresh:
            onUsageRefreshNeeded?()

        case .notify(let id, let title, let body):
            WakeRuntimeSupport.notify(identifier: id, title: title, body: body)

        case .switchAccount(let targetAccountId, let targetNumber, let scheduleAfterEpoch):
            switchTask?.cancel()
            switchTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let target = CodexSwitchTarget(number: targetNumber, accountId: targetAccountId, email: nil)
                let outcome = await CodexAccountSync.shared.performAutomatedSwitch(
                    to: target,
                    forceOpenDesktop: true,
                    onStep: { [weak self] step in
                        guard let self, var job = self.relayJob, job.id == jobId, job.phase == .switching else { return }
                        job.switchStep = step
                        job.updatedAt = Int(Date().timeIntervalSince1970)
                        self.relayJob = job
                    },
                    onCompleted: { [weak self] in
                        self?.onUsageRefreshNeeded?()
                    }
                )

                guard !Task.isCancelled, var job = self.relayJob, job.id == jobId, job.phase == .switching else { return }
                let afterNow = Int(Date().timeIntervalSince1970)

                switch outcome {
                case .switched, .alreadyTarget:
                    // 给重开的 Codex 桌面端一点稳定启动时间再写下一整分任务。
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    guard !Task.isCancelled, var refreshed = self.relayJob, refreshed.id == jobId, refreshed.phase == .switching else { return }
                    let readyNow = Int(Date().timeIntervalSince1970)
                    let safeEpoch = max(
                        scheduleAfterEpoch ?? 0,
                        CodexResumeAutomation.nextWholeMinuteEpoch(after: readyNow, minimumLeadSeconds: 20)
                    )
                    let hm = CodexResumeAutomation.hourMinute(forEpoch: safeEpoch)
                    let autoId = refreshed.managedAutomationId
                    do {
                        try CodexResumeAutomation.schedule(
                            threadId: refreshed.threadId,
                            threadTitle: refreshed.threadTitle,
                            hour: hm.hour,
                            minute: hm.minute,
                            message: refreshed.prompt,
                            codexHome: self.codexHome,
                            nowMs: Int64(readyNow) * 1000,
                            managedId: autoId
                        )
                        refreshed.phase = .scheduled
                        refreshed.currentAccountId = targetAccountId.lowercased()
                        refreshed.nextAccountId = refreshed.otherParticipantAccountId(excluding: targetAccountId)
                        refreshed.nextActionAt = safeEpoch
                        refreshed.scheduledAutomationId = autoId
                        refreshed.switchStep = 0
                        refreshed.consecutiveFailures = 0
                        refreshed.statusReason = nil
                        refreshed.updatedAt = readyNow
                        self.relayJob = refreshed
                        self.persist()
                        self.syncMonitoringResources()
                        self.onUsageRefreshNeeded?()
                    } catch {
                        refreshed.phase = .stoppedError
                        refreshed.statusReason = error.localizedDescription
                        refreshed.updatedAt = readyNow
                        self.relayJob = refreshed
                        self.persist()
                        self.syncMonitoringResources()
                        WakeRuntimeSupport.notify(
                            identifier: "tokei-relay-err-\(jobId)",
                            title: L("自动接力已暂停"),
                            body: error.localizedDescription
                        )
                    }

                case .busy, .blockedCLI:
                    job.phase = .waitingIdle
                    job.switchStep = 0
                    job.updatedAt = afterNow
                    self.relayJob = job
                    self.persist()
                    self.syncMonitoringResources()

                case .failed(let msg):
                    let fails = job.consecutiveFailures + 1
                    job.consecutiveFailures = fails
                    job.switchStep = 0
                    job.updatedAt = afterNow
                    if fails >= CodexRelayPlanner.maxConsecutiveFailures {
                        job.phase = .stoppedError
                        job.statusReason = msg
                        WakeRuntimeSupport.notify(
                            identifier: "tokei-relay-err-\(jobId)",
                            title: L("自动接力已暂停"),
                            body: msg
                        )
                    } else {
                        job.phase = .waitingIdle
                        job.statusReason = msg
                    }
                    self.relayJob = job
                    self.persist()
                    self.syncMonitoringResources()
                }
            }
        }
    }

    // MARK: - 账号额度汇总

    func currentAccountReadings(from reportOverride: CodexReport? = nil) -> [CodexRelayAccountReading] {
        let report = reportOverride ?? latestCodexReport
        let slices = CodexAuthSwitcher.listSlices()
        let activeId = CodexAuthSwitcher.inspectCurrentAuth(codexHome: codexHome)?.accountId
        let registry = CodexAccounts.load()

        var map: [String: CodexRelayAccountReading] = [:]
        if let rows = report?.accountRows, !rows.isEmpty {
            for a in rows {
                let id = a.accountId.lowercased()
                map[id] = CodexRelayAccountReading(
                    accountId: id,
                    number: a.accountBadge,
                    isSignedIn: a.isSignedIn || id == activeId,
                    hasSavedSlice: slices[id] != nil,
                    loginExpired: a.loginExpired == true,
                    fiveHourUsed: a.fiveHourPercent,
                    fiveHourResetAt: a.fiveHourResetTime,
                    fiveHourStale: a.fiveHourIsStale == true,
                    weekUsed: a.weekPercent,
                    weekResetAt: a.weekResetTime,
                    weekStale: a.weekIsStale == true
                )
            }
        } else {
            for (id, entry) in registry.accounts {
                let norm = id.lowercased()
                map[norm] = CodexRelayAccountReading(
                    accountId: norm,
                    number: entry.number,
                    isSignedIn: norm == activeId,
                    hasSavedSlice: slices[norm] != nil,
                    loginExpired: entry.loginExpired == true,
                    fiveHourUsed: entry.p5,
                    fiveHourResetAt: entry.r5,
                    fiveHourStale: entry.p5Stale == true,
                    weekUsed: entry.pw,
                    weekResetAt: entry.rw,
                    weekStale: entry.pwStale == true
                )
            }
        }
        return map.values.sorted { $0.number < $1.number }
    }

    // MARK: - 定时、文件监听与防休眠

    private func syncMonitoringResources() {
        if hasWork {
            if timer == nil {
                let t = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
                    guard let self else { return }
                    Task { @MainActor in await self.tickIfNeeded() }
                }
                t.tolerance = 3
                RunLoop.main.add(t, forMode: .common)
                timer = t
            }
            if sessionsWatcher == nil {
                let sessionsPath = codexHome.appendingPathComponent("sessions", isDirectory: true).path
                if FileManager.default.fileExists(atPath: sessionsPath) {
                    let watcher = FSEventWatcher()
                    let ok = watcher.start(
                        paths: [sessionsPath],
                        latency: 1.5,
                        queue: DispatchQueue.main
                    ) { [weak self] _, _ in
                        guard let self else { return }
                        self.watcherDebounce?.cancel()
                        let work = DispatchWorkItem { [weak self] in
                            guard let self else { return }
                            Task { @MainActor in await self.tickIfNeeded() }
                        }
                        self.watcherDebounce = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
                    }
                    if ok {
                        sessionsWatcher = watcher
                    }
                }
            }
        } else {
            timer?.invalidate()
            timer = nil
            watcherDebounce?.cancel()
            watcherDebounce = nil
            sessionsWatcher?.stop()
            sessionsWatcher = nil
        }

        let needAwake = (relayJob?.phase.isActive == true && relayJob?.keepAwake == true) || !pendingSingleSwitches.isEmpty
        if needAwake {
            beginKeepAwake()
        } else {
            endKeepAwake()
        }
    }

    private func beginKeepAwake() {
        guard sleepActivity == nil else { return }
        sleepActivity = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
            reason: "TokenGlass Codex multi-account auto relay"
        )
    }

    private func endKeepAwake() {
        guard let sleepActivity else { return }
        ProcessInfo.processInfo.endActivity(sleepActivity)
        self.sleepActivity = nil
    }

    private func persist() {
        do {
            try CodexRelayStateStore.save(
                CodexRelayPersistentState(
                    version: 1,
                    relayJob: relayJob,
                    pendingSingleSwitches: pendingSingleSwitches
                ),
                to: stateURL
            )
        } catch {
            TokeiLog.error("Codex relay", "persist failed: \(error)")
        }
    }

    private func showFeedback(_ text: String) {
        feedbackText = text
        feedbackClearTask?.cancel()
        feedbackClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if self?.feedbackText == text {
                    self?.feedbackText = nil
                }
            }
        }
    }
}
