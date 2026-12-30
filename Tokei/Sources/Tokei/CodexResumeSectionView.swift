import AppKit
import SwiftUI

private struct CodexResumeOpenKey: Equatable {
    var expanded: Bool
    var presets: [CodexResumePreset]
    var preferredPresetId: String?
    var savedRelayAccountIds: [String]
}

struct CodexResumePreset: Identifiable, Equatable {
    var id: String
    var badgeNumber: Int?
    var time: CodexResumeTime
    var accountId: String? = nil
    var isSignedIn: Bool = true
}

struct CodexResumeQuickRequest: Equatable {
    var token: Int
    var presetId: String
    var time: CodexResumeTime
}

@MainActor
final class CodexResumeStore: ObservableObject {
    static let shared = CodexResumeStore()

    @Published private(set) var tasks: [CodexResumeTask] = []
    @Published private(set) var recentThreads: [CodexLocalThread] = []
    @Published var feedbackText: String?
    @Published var errorText: String?

    private var refreshGeneration = 0
    private var feedbackClearTask: Task<Void, Never>?

    init() {
        let codexHome = TokeiPaths.codexHomeDir()
        self.tasks = CodexResumeAutomation.listActiveTasks(codexHome: codexHome).filter { !$0.isManagedByRelay }
        self.recentThreads = CodexResumeAutomation.listRecentThreads(codexHome: codexHome, limit: 8)
    }

    func refresh() {
        refreshGeneration &+= 1
        let gen = refreshGeneration
        let codexHome = TokeiPaths.codexHomeDir()
        Task.detached(priority: .userInitiated) {
            let loadedTasks = CodexResumeAutomation.listActiveTasks(codexHome: codexHome).filter { !$0.isManagedByRelay }
            let loadedThreads = CodexResumeAutomation.listRecentThreads(codexHome: codexHome, limit: 8)
            await MainActor.run {
                guard gen == self.refreshGeneration else { return }
                self.tasks = loadedTasks
                self.recentThreads = loadedThreads
            }
        }
    }

    static func singleLinePreview(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func nextEpoch(hour: Int, minute: Int, now: Date = Date(), calendar: Calendar = .current) -> Int {
        var comps = calendar.dateComponents([.year, .month, .day], from: now)
        comps.hour = max(0, min(23, hour))
        comps.minute = max(0, min(59, minute))
        comps.second = 0
        guard let candidate = calendar.date(from: comps) else {
            return Int(now.timeIntervalSince1970) + 60
        }
        if candidate > now {
            return Int(candidate.timeIntervalSince1970)
        }
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: candidate) ?? candidate.addingTimeInterval(86_400)
        return Int(tomorrow.timeIntervalSince1970)
    }

    func schedule(
        thread: CodexLocalThread,
        hour: Int,
        minute: Int,
        message: String,
        autoSwitchTarget: (accountId: String, number: Int)? = nil
    ) {
        let codexHome = TokeiPaths.codexHomeDir()
        do {
            let saved = try CodexResumeAutomation.schedule(
                threadId: thread.id,
                threadTitle: thread.title,
                hour: hour,
                minute: minute,
                message: message,
                codexHome: codexHome
            )
            if let autoSwitchTarget {
                CodexRelayOrchestrator.shared.registerSingleSwitchBinding(
                    automationId: saved.id,
                    targetAccountId: autoSwitchTarget.accountId,
                    targetNumber: autoSwitchTarget.number,
                    targetEpoch: Self.nextEpoch(hour: hour, minute: minute)
                )
            } else {
                CodexRelayOrchestrator.shared.removeSingleSwitchBinding(automationId: saved.id)
            }
            if let idx = tasks.firstIndex(where: { $0.id == saved.id }) {
                tasks[idx] = saved
            } else {
                tasks.append(saved)
            }
            tasks.sort { a, b in
                if a.hour != b.hour { return a.hour < b.hour }
                if a.minute != b.minute { return a.minute < b.minute }
                return a.updatedAtMs > b.updatedAtMs
            }
            errorText = nil
            if let autoSwitchTarget {
                showFeedback(L("已安排 %@ 自动切至账号 %@ 后发送", saved.nextOccurrenceLabel(), "\(autoSwitchTarget.number)"))
            } else {
                showFeedback(L("已安排 %@ 发送「%@」", saved.nextOccurrenceLabel(), Self.singleLinePreview(saved.prompt)))
            }
            refresh()
        } catch {
            errorText = error.localizedDescription
            feedbackText = nil
        }
    }

    func update(
        id: String,
        hour: Int,
        minute: Int,
        message: String,
        autoSwitchTarget: (accountId: String, number: Int)? = nil
    ) {
        let codexHome = TokeiPaths.codexHomeDir()
        let previous = tasks.first { $0.id == id }
        do {
            let updated = try CodexResumeAutomation.update(
                id: id,
                hour: hour,
                minute: minute,
                message: message,
                codexHome: codexHome
            )
            if let autoSwitchTarget {
                CodexRelayOrchestrator.shared.registerSingleSwitchBinding(
                    automationId: updated.id,
                    targetAccountId: autoSwitchTarget.accountId,
                    targetNumber: autoSwitchTarget.number,
                    targetEpoch: Self.nextEpoch(hour: hour, minute: minute)
                )
            } else {
                CodexRelayOrchestrator.shared.removeSingleSwitchBinding(automationId: updated.id)
            }
            if let idx = tasks.firstIndex(where: { $0.id == id }) {
                tasks[idx] = updated
                tasks.sort { a, b in
                    if a.hour != b.hour { return a.hour < b.hour }
                    if a.minute != b.minute { return a.minute < b.minute }
                    return a.updatedAtMs > b.updatedAtMs
                }
            }
            errorText = nil
            let timeChanged = previous.map { $0.hour != updated.hour || $0.minute != updated.minute } ?? true
            let msgChanged = previous.map { $0.prompt != updated.prompt } ?? true
            let previewMsg = Self.singleLinePreview(updated.prompt)
            if timeChanged && msgChanged {
                showFeedback(L("已更新为 %@ 发送「%@」", updated.nextOccurrenceLabel(), previewMsg))
            } else if timeChanged {
                showFeedback(L("已改为 %@ 触发", updated.nextOccurrenceLabel()))
            } else if msgChanged {
                showFeedback(L("已更新发送内容为「%@」", previewMsg))
            } else {
                showFeedback(L("已保存续跑设置"))
            }
            refresh()
        } catch {
            errorText = error.localizedDescription
            feedbackText = nil
        }
    }

    func cancel(id: String) {
        let codexHome = TokeiPaths.codexHomeDir()
        do {
            try CodexResumeAutomation.cancel(id: id, codexHome: codexHome)
            CodexRelayOrchestrator.shared.removeSingleSwitchBinding(automationId: id)
            errorText = nil
            showFeedback(L("已取消定时续跑"))
            refresh()
        } catch {
            errorText = error.localizedDescription
            feedbackText = nil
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

/// 5h 额度用尽且还没有安排续跑任务时，紧贴额度条下方出现的快捷引导条。
struct CodexDepletedResumeBanner: View {
    var resetTime: CodexResumeTime
    var onQuickSetup: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.warnRed)
            Text(L("5h 额度已用尽 · %@ 恢复", resetTime.hhmm))
                .font(.num(Theme.fontSize(10.5)))
                .foregroundStyle(Theme.warnRed)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: onQuickSetup) {
                Text(L("设恢复后续跑"))
                    .ink(10, Theme.tPrimary, weight: .semibold)
                    .padding(.horizontal, 8).padding(.vertical, 3.5)
                    .background(Capsule().fill(Theme.controlFill))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 9).padding(.vertical, 6.5)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.warnRed.opacity(0.09)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Theme.warnRed.opacity(0.26), lineWidth: 0.5))
    }
}

/// Codex 卡底部的可折叠「恢复后继续」区（方案 B：双标签独立模式，单次续跑 | 循环接力）：
/// - 单账号下保持原样单次续跑界面；
/// - 多账号且已保存 2+ 个登录态切片时，顶部显示「单次续跑 | 循环接力」分段切换。
struct CodexResumeSection: View {
    var presets: [CodexResumePreset]
    var preferredPresetId: String?
    var accounts: [CodexAccountReport] = []
    @Binding var expanded: Bool
    @Binding var quickRequest: CodexResumeQuickRequest?

    @ObservedObject private var store = CodexResumeStore.shared
    @ObservedObject private var relay = CodexRelayOrchestrator.shared
    @ObservedObject private var codexSync = CodexAccountSync.shared
    @AppStorage(AppPreferences.accountsCodexResumeTab.name) private var activeTab = AppPreferences.accountsCodexResumeTab.defaultValue

    @State private var selectedThreadId: String?
    @State private var showAllThreads = false
    @State private var selectedPresetId: String = "custom"
    @State private var customTime = CodexResumeTime(hour: 1, minute: 0)
    @State private var messageDraft: String = CodexResumeAutomation.defaultMessage
    @State private var showFormWhenHasTasks = false
    @State private var showHelp = false

    @State private var editingTaskId: String?
    @State private var editPresetId: String = "custom"
    @State private var editCustomTime = CodexResumeTime(hour: 1, minute: 0)
    @State private var editMessageDraft: String = CodexResumeAutomation.defaultMessage

    // 循环接力新建表单状态
    @State private var showRelayFormWhenActive = false
    @State private var relayParticipantIds: Set<String> = []
    @State private var relayStartMode: String = "now" // "now" | "timed"
    @State private var relayCustomTime = CodexResumeTime(hour: 1, minute: 0)
    @State private var relayMessageDraft: String = CodexResumeAutomation.defaultMessage
    @State private var relayTriggerMode: CodexRelayTriggerMode = .onLimitOnly
    @State private var relayMaxRounds: Int = 0
    @State private var relayKeepAwake: Bool = true
    @State private var showRelayHelp = false

    // 循环接力行内编辑状态
    @State private var editingRelay = false
    @State private var editRelayMessage: String = CodexResumeAutomation.defaultMessage
    @State private var editRelayTriggerMode: CodexRelayTriggerMode = .onLimitOnly
    @State private var editRelayMaxRounds: Int = 0
    @State private var editRelayKeepAwake: Bool = true

    private var previewMode: String? {
        guard RenderMode.offscreen else { return nil }
        return ProcessInfo.processInfo.environment["TOKEI_CODEX_RELAY_PREVIEW"]
    }

    private var relayAccent: Color {
        Color(light: Color(hex: 0x8944AB), dark: Color(hex: 0xBF5AF2))
    }

    private var savedRelayAccounts: [CodexAccountReport] {
        if previewMode != nil {
            return accounts.sorted { $0.accountBadge < $1.accountBadge }
        }
        return accounts.filter { $0.isSignedIn || codexSync.hasSlice(forAccountId: $0.accountId) }
            .sorted { $0.accountBadge < $1.accountBadge }
    }

    private var displayRelayJob: CodexRelayJob? {
        if let mode = previewMode {
            let now = Int(Date().timeIntervalSince1970)
            let acct1 = accounts.first { $0.accountBadge == 1 }?.accountId ?? "acct-1"
            let acct2 = accounts.first { $0.accountBadge == 2 }?.accountId ?? "acct-2"
            switch mode {
            case "scheduled":
                return CodexRelayJob(
                    id: "preview-sched",
                    threadId: "t1",
                    threadTitle: "学习 AI 短视频工作流",
                    prompt: "继续任务",
                    participantAccountIds: [acct1, acct2],
                    triggerMode: .onLimitOnly,
                    maxRounds: 0,
                    keepAwake: true,
                    phase: .scheduled,
                    completedRounds: 0,
                    currentAccountId: acct1,
                    nextAccountId: acct2,
                    nextActionAt: now + 60,
                    roundBaselineTimestampMs: 0,
                    createdAt: now - 30,
                    updatedAt: now
                )
            case "running":
                return CodexRelayJob(
                    id: "preview-run",
                    threadId: "t1",
                    threadTitle: "学习 AI 短视频工作流",
                    prompt: "继续任务",
                    participantAccountIds: [acct1, acct2],
                    triggerMode: .onLimitOnly,
                    maxRounds: 0,
                    keepAwake: true,
                    phase: .running,
                    completedRounds: 0,
                    currentAccountId: acct1,
                    nextAccountId: acct2,
                    nextActionAt: now + 9_360,
                    roundBaselineTimestampMs: Int64((now - 600) * 1000),
                    roundStartedAt: now - 600,
                    createdAt: now - 900,
                    updatedAt: now
                )
            case "waiting":
                return CodexRelayJob(
                    id: "preview-wait",
                    threadId: "t1",
                    threadTitle: "学习 AI 短视频工作流",
                    prompt: "继续任务，开启目标模式，把今天定好的章节做完。",
                    participantAccountIds: [acct1, acct2],
                    triggerMode: .onLimitOnly,
                    maxRounds: 0,
                    keepAwake: true,
                    phase: .waitingQuota,
                    completedRounds: 1,
                    currentAccountId: acct1,
                    nextAccountId: acct2,
                    nextActionAt: now + 9_360,
                    roundBaselineTimestampMs: 0,
                    createdAt: now - 3600,
                    updatedAt: now
                )
            case "switching":
                return CodexRelayJob(
                    id: "preview-switch",
                    threadId: "t1",
                    threadTitle: "学习 AI 短视频工作流",
                    prompt: "继续任务，开启目标模式，把今天定好的章节做完。",
                    participantAccountIds: [acct1, acct2],
                    triggerMode: .onLimitOnly,
                    maxRounds: 6,
                    keepAwake: true,
                    phase: .switching,
                    completedRounds: 1,
                    currentAccountId: acct1,
                    nextAccountId: acct2,
                    nextActionAt: now,
                    roundBaselineTimestampMs: 0,
                    switchStep: 1,
                    createdAt: now - 3600,
                    updatedAt: now
                )
            default:
                return nil
            }
        }
        return relay.relayJob
    }

    private var hasMultiAccountRelay: Bool {
        savedRelayAccounts.count >= 2 || displayRelayJob != nil || previewMode != nil
    }

    private var resolvedActiveTab: String {
        guard hasMultiAccountRelay else { return "single" }
        if previewMode != nil { return "relay" }
        return activeTab == "relay" ? "relay" : "single"
    }

    private var summaryText: some View {
        Group {
            if let job = displayRelayJob {
                let info = relaySummaryInfo(for: job)
                HStack(spacing: 4) {
                    Circle().fill(info.color).frame(width: 6, height: 6)
                    Text(info.text)
                        .font(.num(Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.tSecondary)
                        .lineLimit(1)
                }
            } else if let soonest = store.tasks.first {
                HStack(spacing: 4) {
                    Circle().fill(Theme.codex).frame(width: 6, height: 6)
                    Text(L("%@ · %@ 个", soonest.hhmm, "\(store.tasks.count)"))
                        .font(.num(Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.tSecondary)
                }
            } else {
                Text(L("未设置"))
                    .font(.system(size: Theme.fontSize(10.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AccountDisclosureRow(
                icon: "play.circle",
                iconColor: Theme.codex,
                title: L("恢复后继续"),
                expanded: $expanded
            ) {
                summaryText
            }
            DisclosureReveal(open: expanded) {
                VStack(alignment: .leading, spacing: 10) {
                    if hasMultiAccountRelay {
                        modeSegmentedBar
                    }

                    if resolvedActiveTab == "relay" {
                        relayTabBody
                    } else {
                        singleTabBody
                    }
                }
                .padding(.top, 6).padding(.bottom, 6)
            }
        }
        .onAppear {
            syncDefaultPresetIfNeeded(presets: presets, preferredPresetId: preferredPresetId)
            syncDefaultRelayParticipants()
            if previewMode != nil {
                activeTab = "relay"
            }
            store.refresh()
            if RenderMode.offscreen && ProcessInfo.processInfo.environment["TOKEI_CODEX_RESUME_EDIT"] == "1",
               editingTaskId == nil,
               let first = store.tasks.first {
                beginEditing(first)
            }
        }
        .onChange(of: CodexResumeOpenKey(
            expanded: expanded,
            presets: presets,
            preferredPresetId: preferredPresetId,
            savedRelayAccountIds: savedRelayAccounts.map { $0.accountId.lowercased() }
        )) { state in
            if state.expanded {
                syncDefaultPresetIfNeeded(presets: state.presets, preferredPresetId: state.preferredPresetId)
                syncDefaultRelayParticipants(validIds: Set(state.savedRelayAccountIds))
                store.refresh()
            }
        }
        .onChange(of: quickRequest) { req in
            guard let req else { return }
            activeTab = "single"
            showFormWhenHasTasks = true
            editingTaskId = nil
            selectedPresetId = req.presetId
            customTime = req.time
            if selectedThreadId == nil {
                selectedThreadId = store.recentThreads.first?.id
            }
            store.refresh()
            quickRequest = nil
        }
    }

    // MARK: - 方案 B 顶部双标签分段切换

    private var modeSegmentedBar: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let hasActiveRelay = displayRelayJob?.phase.isActive == true
        return HStack(spacing: 3) {
            modeTabButton(
                id: "single",
                title: L("单次续跑"),
                dotColor: nil,
                count: store.tasks.isEmpty ? nil : store.tasks.count
            )
            modeTabButton(
                id: "relay",
                title: L("循环接力"),
                dotColor: hasActiveRelay ? relayAccent : Theme.codex,
                count: nil
            )
        }
        .padding(3)
        .background(shape.fill(Theme.controlFill.opacity(0.45)))
        .overlay(shape.stroke(Theme.separator, lineWidth: 0.6))
    }

    private func modeTabButton(id: String, title: String, dotColor: Color?, count: Int?) -> some View {
        let selected = resolvedActiveTab == id
        let pillShape = RoundedRectangle(cornerRadius: 7.5, style: .continuous)
        return Button {
            withAnimation(Motion.page) { activeTab = id }
        } label: {
            HStack(spacing: 5) {
                if let dotColor {
                    Circle().fill(dotColor).frame(width: 6, height: 6)
                }
                Text(title)
                    .font(.system(size: Theme.fontSize(11), weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Theme.tPrimary : Theme.tSecondary)
                if let count {
                    Text("\(count)")
                        .font(.num(Theme.fontSize(9.5), .semibold))
                        .foregroundStyle(selected ? Theme.codex : Theme.tTertiary)
                        .padding(.horizontal, 5).padding(.vertical, 0.5)
                        .background(Capsule().fill(selected ? Theme.codex.opacity(0.16) : Theme.controlFill))
                }
            }
            .frame(maxWidth: .infinity, minHeight: 26)
            .background(
                pillShape.fill(selected ? Color(light: .white, dark: Color.white.opacity(0.18)) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 页签 1：单次续跑

    @ViewBuilder
    private var singleTabBody: some View {
        if let feedback = store.feedbackText {
            statusStrip(text: feedback, color: Theme.okGreen, icon: "checkmark.circle.fill")
        }
        if let error = store.errorText {
            statusStrip(text: error, color: Theme.warnRed, icon: "exclamationmark.triangle.fill")
        }

        if !store.tasks.isEmpty {
            scheduledTasksCard
        }

        if !store.tasks.isEmpty && !showFormWhenHasTasks {
            addAnotherButton
        }

        if store.tasks.isEmpty || showFormWhenHasTasks {
            newTaskCard
        }
    }

    private var scheduledTasksCard: some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Circle().fill(Theme.codex).frame(width: 6, height: 6)
                Text(L("已安排"))
                    .ink(11, Theme.tPrimary, weight: .semibold)
                Text("\(store.tasks.count)")
                    .font(.num(Theme.fontSize(9.5), .semibold))
                    .foregroundStyle(Theme.codex)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(Theme.codex.opacity(0.16)))
                Spacer(minLength: 4)
                Text(L("与 Codex 同步"))
                    .ink(10, Theme.tTertiary)
            }
            .padding(.horizontal, 11).padding(.vertical, 7.5)

            Rectangle().fill(Theme.separator).frame(height: 0.5)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(store.tasks.enumerated()), id: \.element.id) { index, task in
                    if index > 0 {
                        Rectangle().fill(Theme.separator).frame(height: 0.5)
                            .padding(.vertical, 8)
                    }
                    taskRow(task)
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 9)
        }
        .background(
            shape.fill(
                LinearGradient(
                    colors: [Theme.codex.opacity(0.09), Theme.cardFill],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        )
        .overlay(shape.stroke(Theme.codex.opacity(0.26), lineWidth: 0.75))
        .clipShape(shape)
    }

    private func taskRow(_ task: CodexResumeTask) -> some View {
        let isEditing = editingTaskId == task.id
        let binding = relay.singleSwitchBinding(for: task.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Circle().fill(Theme.codex).frame(width: 6, height: 6)
                Text(task.threadTitle)
                    .ink(11.5, Theme.tPrimary, weight: .semibold)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Button {
                    withAnimation(Motion.disclose(opening: !isEditing)) {
                        if isEditing {
                            editingTaskId = nil
                        } else {
                            beginEditing(task)
                        }
                    }
                } label: {
                    Image(systemName: "pencil")
                        .ink(9.5, isEditing ? Theme.codex : Theme.tSecondary, weight: .semibold)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(isEditing ? Theme.codex.opacity(0.16) : Theme.controlFill))
                }
                .buttonStyle(.plain)
                .tip(L("编辑续跑任务"))

                Button {
                    store.cancel(id: task.id)
                    if editingTaskId == task.id { editingTaskId = nil }
                } label: {
                    Image(systemName: "xmark")
                        .ink(9, Theme.tSecondary, weight: .bold)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Theme.controlFill))
                }
                .buttonStyle(.plain)
                .tip(L("取消定时续跑"))
            }

            HStack(spacing: 6) {
                Text(task.nextOccurrenceLabel())
                    .font(.num(Theme.fontSize(10), .semibold))
                    .foregroundStyle(Theme.codex)
                    .padding(.horizontal, 6.5).padding(.vertical, 1.5)
                    .background(Capsule().fill(Theme.codex.opacity(0.15)))
                if let binding {
                    HStack(spacing: 3) {
                        Text(L("切至"))
                        AccountBadge(number: binding.targetNumber, tint: Theme.codex, size: 12)
                    }
                    .ink(9.5, Theme.codex, weight: .semibold)
                    .padding(.horizontal, 5.5).padding(.vertical, 1.5)
                    .background(Capsule().fill(Theme.codex.opacity(0.13)))
                }
                Text(L("「%@」", CodexResumeStore.singleLinePreview(task.prompt)))
                    .ink(10, Theme.tTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.leading, 13)

            if isEditing {
                Rectangle().fill(Theme.separator).frame(height: 0.5)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 8) {
                    let preview = resolvedTime(presetId: editPresetId, custom: editCustomTime)
                    let editSwitch = autoSwitchTarget(forPresetId: editPresetId)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(L("触发时间"))
                                .ink(10.5, Theme.tSecondary, weight: .semibold)
                            Spacer()
                            Text(nextLabel(for: preview))
                                .font(.num(Theme.fontSize(10.5), .semibold))
                                .foregroundStyle(Theme.codex)
                        }
                        presetButtonsRow(selectedId: $editPresetId, custom: $editCustomTime)
                        if editPresetId == "custom" || presets.isEmpty || !presets.prefix(3).contains(where: { $0.id == editPresetId }) {
                            customTimePickerRow(time: $editCustomTime)
                        }
                        if let editSwitch {
                            autoSwitchHint(number: editSwitch.number)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(L("到点发送的消息"))
                            .ink(10.5, Theme.tSecondary, weight: .semibold)
                        messageInputField(text: $editMessageDraft) {
                            let target = resolvedTime(presetId: editPresetId, custom: editCustomTime)
                            let timeChanged = target.hour != task.hour || target.minute != task.minute
                            let effectiveSwitch = timeChanged
                                ? autoSwitchTarget(forPresetId: editPresetId)
                                : relay.singleSwitchBinding(for: task.id).map { ($0.targetAccountId, $0.targetNumber) }
                            store.update(
                                id: task.id,
                                hour: target.hour,
                                minute: target.minute,
                                message: editMessageDraft,
                                autoSwitchTarget: effectiveSwitch
                            )
                            withAnimation(Motion.disclose(opening: false)) { editingTaskId = nil }
                        }
                    }

                    HStack(spacing: 6) {
                        Spacer()
                        Button(L("取消")) {
                            withAnimation(Motion.disclose(opening: false)) { editingTaskId = nil }
                        }
                        .buttonStyle(.plain)
                        .ink(10.5, Theme.tSecondary, weight: .medium)
                        .padding(.horizontal, 8).padding(.vertical, 3.5)

                        Button(L("保存修改")) {
                            let target = resolvedTime(presetId: editPresetId, custom: editCustomTime)
                            let timeChanged = target.hour != task.hour || target.minute != task.minute
                            let effectiveSwitch = timeChanged
                                ? autoSwitchTarget(forPresetId: editPresetId)
                                : relay.singleSwitchBinding(for: task.id).map { ($0.targetAccountId, $0.targetNumber) }
                            store.update(
                                id: task.id,
                                hour: target.hour,
                                minute: target.minute,
                                message: editMessageDraft,
                                autoSwitchTarget: effectiveSwitch
                            )
                            withAnimation(Motion.disclose(opening: false)) { editingTaskId = nil }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: Theme.fontSize(10), weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Capsule().fill(Color.accentColor))
                    }
                }
            }
        }
    }

    private var addAnotherButton: some View {
        Button {
            withAnimation(Motion.disclose(opening: true)) {
                showFormWhenHasTasks = true
                syncDefaultPresetIfNeeded(presets: presets, preferredPresetId: preferredPresetId)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "plus")
                    .font(.system(size: Theme.fontSize(9.5), weight: .semibold))
                Text(L("再给一个对话设续跑"))
                    .font(.system(size: Theme.fontSize(10.5), weight: .medium))
            }
            .foregroundStyle(Theme.tSecondary)
            .frame(maxWidth: .infinity, minHeight: 30)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 0.75, dash: [3.5, 3]))
                    .foregroundStyle(Theme.separator)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var newTaskCard: some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        let chosenThread = store.recentThreads.first { $0.id == selectedThreadId } ?? store.recentThreads.first
        let targetTime = resolvedTime(presetId: selectedPresetId, custom: customTime)
        let pendingSwitch = autoSwitchTarget(forPresetId: selectedPresetId)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(L("新建续跑"))
                    .ink(11, Theme.tPrimary, weight: .semibold)
                Spacer(minLength: 4)
                Button { store.refresh() } label: {
                    Image(systemName: "arrow.clockwise")
                        .ink(9.5, Theme.tSecondary, weight: .semibold)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Theme.controlFill))
                }
                .buttonStyle(.plain)
                .tip(L("刷新对话与定时任务列表"))

                if !store.tasks.isEmpty {
                    Button {
                        withAnimation(Motion.disclose(opening: false)) { showFormWhenHasTasks = false }
                    } label: {
                        Image(systemName: "xmark")
                            .ink(9, Theme.tSecondary, weight: .bold)
                            .frame(width: 20, height: 20)
                            .background(Circle().fill(Theme.controlFill))
                    }
                    .buttonStyle(.plain)
                    .tip(L("收起新建区"))
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 7.5)

            Rectangle().fill(Theme.separator).frame(height: 0.5)

            VStack(alignment: .leading, spacing: 10) {
                threadPickerSection

                Rectangle().fill(Theme.separator).frame(height: 0.5)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        stepHeader(number: "2", title: L("触发时间"))
                        Spacer()
                        Text(nextLabel(for: targetTime))
                            .font(.num(Theme.fontSize(10.5), .semibold))
                            .foregroundStyle(Theme.codex)
                    }
                    presetButtonsRow(selectedId: $selectedPresetId, custom: $customTime)
                    if selectedPresetId == "custom" || presets.isEmpty || !presets.prefix(3).contains(where: { $0.id == selectedPresetId }) {
                        customTimePickerRow(time: $customTime)
                    }
                    if let pendingSwitch {
                        autoSwitchHint(number: pendingSwitch.number)
                    }
                }

                Rectangle().fill(Theme.separator).frame(height: 0.5)

                VStack(alignment: .leading, spacing: 6) {
                    stepHeader(number: "3", title: L("到点发送的消息"))
                    messageInputField(text: $messageDraft) {
                        guard let chosenThread else { return }
                        let time = resolvedTime(presetId: selectedPresetId, custom: customTime)
                        store.schedule(
                            thread: chosenThread,
                            hour: time.hour,
                            minute: time.minute,
                            message: messageDraft,
                            autoSwitchTarget: autoSwitchTarget(forPresetId: selectedPresetId)
                        )
                        showFormWhenHasTasks = false
                    }
                }

                HStack(spacing: 6) {
                    Button {
                        withAnimation(Motion.disclose(opening: !showHelp)) { showHelp.toggle() }
                    } label: {
                        Text("?")
                            .ink(10, showHelp ? Theme.tPrimary : Theme.tTertiary, weight: .bold)
                            .frame(width: 17, height: 17)
                            .background(Circle().fill(showHelp ? Theme.controlFill : Color.clear))
                            .overlay(Circle().stroke(Theme.separator, lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    .tip(L("查看运行说明"))

                    Text(L("免额度直接写入"))
                        .ink(10, Theme.tTertiary)
                    Spacer(minLength: 4)

                    Button {
                        guard let chosenThread else { return }
                        let time = resolvedTime(presetId: selectedPresetId, custom: customTime)
                        store.schedule(
                            thread: chosenThread,
                            hour: time.hour,
                            minute: time.minute,
                            message: messageDraft,
                            autoSwitchTarget: autoSwitchTarget(forPresetId: selectedPresetId)
                        )
                        showFormWhenHasTasks = false
                    } label: {
                        Text(L("保存定时续跑"))
                            .font(.system(size: Theme.fontSize(10.5), weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 13).padding(.vertical, 5.5)
                            .background(Capsule().fill(Color.accentColor))
                            .opacity(chosenThread == nil ? 0.45 : 1)
                    }
                    .buttonStyle(.plain)
                    .disabled(chosenThread == nil)
                }

                if showHelp {
                    Text(L("直接写本机 Codex 定时任务，不耗额度；若选了未登录账号的恢复时间，到点前会自动帮你切号再发送。"))
                        .ink(10, Theme.tSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.controlFill.opacity(0.35)))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Theme.separator, lineWidth: 0.5))
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 10)
        }
        .background(shape.fill(Theme.cardFill))
        .overlay(shape.stroke(Theme.cardEdge, lineWidth: 0.75))
        .clipShape(shape)
    }

    // MARK: - 页签 2：循环接力（方案 B）

    @ViewBuilder
    private var relayTabBody: some View {
        if let feedback = relay.feedbackText {
            statusStrip(text: feedback, color: Theme.okGreen, icon: "checkmark.circle.fill")
        }
        if let error = relay.errorText {
            statusStrip(text: error, color: Theme.warnRed, icon: "exclamationmark.triangle.fill")
        }

        if let job = displayRelayJob {
            relayMonitorCard(job)
        }

        if displayRelayJob != nil && !showRelayFormWhenActive && previewMode != "setup" {
            Button {
                withAnimation(Motion.disclose(opening: true)) {
                    showRelayFormWhenActive = true
                    syncDefaultRelayParticipants()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                        .font(.system(size: Theme.fontSize(9.5), weight: .semibold))
                    Text(L("新建 / 替换循环接力"))
                        .font(.system(size: Theme.fontSize(10.5), weight: .medium))
                }
                .foregroundStyle(Theme.tSecondary)
                .frame(maxWidth: .infinity, minHeight: 30)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(style: StrokeStyle(lineWidth: 0.75, dash: [3.5, 3]))
                        .foregroundStyle(Theme.separator)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }

        if displayRelayJob == nil || showRelayFormWhenActive || previewMode == "setup" {
            newRelayCard
        }
    }

    private func relayMonitorCard(_ job: CodexRelayJob) -> some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        let style = relayStyle(for: job.phase)
        let roundLabel: String = {
            if job.phase == .completed { return L("共跑 %@ 轮", "\(job.completedRounds)") }
            if job.isUnlimitedRounds {
                if job.phase == .scheduled && job.completedRounds == 0 { return L("待启动 · 不限") }
                let cur = max(1, job.completedRounds + (job.phase == .running ? 1 : 0))
                return L("第 %@ 轮 · 不限", "\(cur)")
            }
            if job.phase == .scheduled && job.completedRounds == 0 { return L("待启动") }
            return L("第 %@/%@ 轮", "\(min(job.completedRounds + (job.phase == .running ? 1 : 0), job.maxRounds))", "\(job.maxRounds)")
        }()

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Circle().fill(style.color).frame(width: 6, height: 6)
                Text(L("自动接力"))
                    .ink(11, Theme.tPrimary, weight: .semibold)
                Text(style.chipText(roundLabel: roundLabel))
                    .font(.num(Theme.fontSize(9.5), .semibold))
                    .foregroundStyle(style.color)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(style.color.opacity(0.16)))
                Spacer(minLength: 4)
                Text(style.rightText(for: job, accounts: accounts))
                    .ink(10, Theme.tTertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11).padding(.vertical, 7.5)

            Rectangle().fill(Theme.separator).frame(height: 0.5)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle().fill(style.color).frame(width: 6, height: 6)
                    Text(job.threadTitle)
                        .ink(11.5, Theme.tPrimary, weight: .semibold)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)

                    if job.phase.isActive || job.phase == .paused {
                        Button {
                            relay.togglePause()
                        } label: {
                            Image(systemName: job.phase == .paused ? "play.fill" : "pause.fill")
                                .ink(9, job.phase == .paused ? Theme.codex : Theme.tSecondary, weight: .bold)
                                .frame(width: 22, height: 22)
                                .background(Circle().fill(job.phase == .paused ? Theme.codex.opacity(0.16) : Theme.controlFill))
                        }
                        .buttonStyle(.plain)
                        .tip(job.phase == .paused ? L("继续自动接力") : L("暂停自动接力"))
                    }

                    Button {
                        withAnimation(Motion.disclose(opening: !editingRelay)) {
                            if editingRelay {
                                editingRelay = false
                            } else {
                                editingRelay = true
                                editRelayMessage = job.prompt
                                editRelayTriggerMode = job.triggerMode
                                editRelayMaxRounds = job.maxRounds
                                editRelayKeepAwake = job.keepAwake
                            }
                        }
                    } label: {
                        Image(systemName: "pencil")
                            .ink(9.5, editingRelay ? relayAccent : Theme.tSecondary, weight: .semibold)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(editingRelay ? relayAccent.opacity(0.16) : Theme.controlFill))
                    }
                    .buttonStyle(.plain)
                    .tip(L("编辑接力规则"))

                    Button {
                        if job.phase.isActive || job.phase == .paused {
                            relay.cancelRelay()
                        } else {
                            relay.dismissFinishedRelay()
                        }
                        editingRelay = false
                    } label: {
                        Image(systemName: "xmark")
                            .ink(9, Theme.tSecondary, weight: .bold)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(Theme.controlFill))
                    }
                    .buttonStyle(.plain)
                    .tip((job.phase.isActive || job.phase == .paused) ? L("取消自动接力") : L("清除记录"))
                }

                HStack(spacing: 6) {
                    Text(relayStatusPillText(for: job))
                        .font(.num(Theme.fontSize(10), .semibold))
                        .foregroundStyle(style.color)
                        .padding(.horizontal, 6.5).padding(.vertical, 1.5)
                        .background(Capsule().fill(style.color.opacity(0.15)))
                    Text(L("「%@」", CodexResumeStore.singleLinePreview(job.prompt)))
                        .ink(10, Theme.tTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.leading, 12)

                if job.phase == .switching {
                    relaySwitchingSteps(step: job.switchStep)
                } else if job.phase.isActive {
                    relayFlowStrip(for: job)
                }

                relayFootnote(for: job, styleColor: style.color)

                if editingRelay {
                    Rectangle().fill(Theme.separator).frame(height: 0.5)
                    VStack(alignment: .leading, spacing: 8) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(L("续跑消息"))
                                .ink(10, Theme.tSecondary, weight: .semibold)
                            messageInputField(text: $editRelayMessage) {
                                relay.updateRelay(
                                    prompt: editRelayMessage,
                                    triggerMode: editRelayTriggerMode,
                                    maxRounds: editRelayMaxRounds,
                                    keepAwake: editRelayKeepAwake
                                )
                                withAnimation(Motion.disclose(opening: false)) { editingRelay = false }
                            }
                        }

                        relayRuleControls(
                            triggerMode: $editRelayTriggerMode,
                            maxRounds: $editRelayMaxRounds,
                            keepAwake: $editRelayKeepAwake
                        )

                        HStack(spacing: 6) {
                            Spacer()
                            Button(L("取消")) {
                                withAnimation(Motion.disclose(opening: false)) { editingRelay = false }
                            }
                            .buttonStyle(.plain)
                            .ink(10.5, Theme.tSecondary, weight: .medium)
                            .padding(.horizontal, 8).padding(.vertical, 3.5)

                            Button(L("保存修改")) {
                                relay.updateRelay(
                                    prompt: editRelayMessage,
                                    triggerMode: editRelayTriggerMode,
                                    maxRounds: editRelayMaxRounds,
                                    keepAwake: editRelayKeepAwake
                                )
                                withAnimation(Motion.disclose(opening: false)) { editingRelay = false }
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: Theme.fontSize(10), weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(Capsule().fill(relayAccent))
                        }
                    }
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 9)
        }
        .background(
            shape.fill(
                LinearGradient(
                    colors: [style.color.opacity(0.11), Theme.cardFill],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        )
        .overlay(shape.stroke(style.color.opacity(0.32), lineWidth: 0.75))
        .clipShape(shape)
    }

    private func relayAccountReadings(now: Int) -> [CodexRelayAccountReading] {
        if let mode = previewMode {
            let acct1Id = accounts.first { $0.accountBadge == 1 }?.accountId ?? "acct-1"
            let acct2Id = accounts.first { $0.accountBadge == 2 }?.accountId ?? "acct-2"
            if mode == "running" {
                return [
                    CodexRelayAccountReading(
                        accountId: acct1Id, number: 1, isSignedIn: true, hasSavedSlice: true,
                        fiveHourUsed: 61, fiveHourResetAt: now + 4 * 3600 + 21 * 60,
                        weekUsed: 51, weekResetAt: now + 6 * 86_400
                    ),
                    CodexRelayAccountReading(
                        accountId: acct2Id, number: 2, isSignedIn: false, hasSavedSlice: true,
                        fiveHourUsed: 100, fiveHourResetAt: now + 2 * 3600 + 35 * 60,
                        weekUsed: 40, weekResetAt: now + 5 * 86_400
                    ),
                ]
            }
            if mode == "waiting" {
                return [
                    CodexRelayAccountReading(
                        accountId: acct1Id, number: 1, isSignedIn: true, hasSavedSlice: true,
                        fiveHourUsed: 100, fiveHourResetAt: now + 4 * 3600 + 21 * 60,
                        weekUsed: 51, weekResetAt: now + 6 * 86_400
                    ),
                    CodexRelayAccountReading(
                        accountId: acct2Id, number: 2, isSignedIn: false, hasSavedSlice: true,
                        fiveHourUsed: 100, fiveHourResetAt: now + 2 * 3600 + 35 * 60,
                        weekUsed: 40, weekResetAt: now + 5 * 86_400
                    ),
                ]
            }
        }
        return accounts.map { acct in
            CodexRelayAccountReading(
                accountId: acct.accountId,
                number: acct.accountBadge,
                isSignedIn: acct.isSignedIn,
                hasSavedSlice: previewMode != nil || acct.isSignedIn || codexSync.hasSlice(forAccountId: acct.accountId),
                loginExpired: acct.loginExpired == true,
                fiveHourUsed: acct.fiveHourPercent,
                fiveHourResetAt: acct.fiveHourResetTime,
                fiveHourStale: acct.fiveHourIsStale == true,
                weekUsed: acct.weekPercent,
                weekResetAt: acct.weekResetTime,
                weekStale: acct.weekIsStale == true
            )
        }
    }

    private func relayFlowStrip(for job: CodexRelayJob) -> some View {
        let now = Int(Date().timeIntervalSince1970)
        let steps = CodexRelayPlanner.buildTimeline(
            job: job,
            accounts: relayAccountReadings(now: now),
            now: now,
            maxSteps: 4
        )
        let activeColor = relayStyle(for: job.phase).color

        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { idx, step in
                let isFirst = idx == 0
                let isLast = idx == steps.count - 1
                let isDone = step.status == .done
                let isActive = step.status == .active
                let nodeColor: Color = isActive ? activeColor : (isDone ? Theme.tTertiary : Theme.tTertiary.opacity(0.65))
                let badgeTint: Color = isActive ? activeColor : (isDone ? Theme.tTertiary : Theme.tSecondary)
                let lineColor = Theme.separator.opacity(0.9)

                HStack(spacing: 6) {
                    ZStack {
                        VStack(spacing: 0) {
                            Rectangle()
                                .fill(isFirst ? Color.clear : lineColor)
                                .frame(width: 1)
                            Rectangle()
                                .fill(isLast ? Color.clear : lineColor)
                                .frame(width: 1)
                        }
                        if isDone {
                            ZStack {
                                Circle().fill(Theme.controlFill).frame(width: 11, height: 11)
                                Image(systemName: "checkmark")
                                    .font(.system(size: Theme.fontSize(6.5), weight: .bold))
                                    .foregroundStyle(Theme.tSecondary)
                            }
                        } else if isActive {
                            ZStack {
                                Circle().fill(activeColor.opacity(0.24)).frame(width: 11, height: 11)
                                Circle().fill(activeColor).frame(width: 6, height: 6)
                            }
                        } else {
                            Circle()
                                .fill(Theme.cardFill)
                                .frame(width: 7, height: 7)
                                .overlay(Circle().stroke(nodeColor, lineWidth: 1.1))
                        }
                    }
                    .frame(width: 12, height: 24)

                    AccountBadge(number: step.accountNumber, tint: badgeTint, size: 13.5)
                        .opacity(isDone ? 0.65 : 1)

                    Text(step.timeLabel)
                        .font(.num(Theme.fontSize(10), isActive ? .semibold : .medium))
                        .foregroundStyle(isActive ? activeColor : (isDone ? Theme.tTertiary : (step.isProjected ? Theme.tSecondary : Theme.tPrimary)))
                        .lineLimit(1)
                        .fixedSize()

                    Spacer(minLength: 4)

                    Text(step.detail)
                        .font(.num(Theme.fontSize(9.5), isActive ? .medium : .regular))
                        .foregroundStyle(isActive ? Theme.tPrimary.opacity(0.88) : Theme.tTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        .fill(isActive ? activeColor.opacity(0.11) : Color.clear)
                )
            }
        }
        .padding(.horizontal, 4).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.controlFill.opacity(0.32)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Theme.separator, lineWidth: 0.5))
    }

    private func relaySwitchingSteps(step: Int) -> some View {
        let labels = [L("确认空闲"), L("切号同步"), L("重开续跑")]
        return HStack(spacing: 5) {
            ForEach(0..<3, id: \.self) { idx in
                let isDone = idx < step
                let isCur = idx == step
                let color: Color = isDone ? Theme.okGreen : (isCur ? Theme.warnOrange : Theme.tTertiary)
                HStack(spacing: 3) {
                    if isDone {
                        Image(systemName: "checkmark").font(.system(size: Theme.fontSize(8.5), weight: .bold))
                    } else if isCur {
                        Circle().fill(color).frame(width: 5, height: 5)
                    }
                    Text(labels[idx])
                        .font(.system(size: Theme.fontSize(9.5), weight: isDone || isCur ? .semibold : .regular))
                }
                .foregroundStyle(color)
                .frame(maxWidth: .infinity, minHeight: 24)
                .background(RoundedRectangle(cornerRadius: 7.5, style: .continuous).fill(isDone || isCur ? color.opacity(0.14) : Theme.controlFill.opacity(0.35)))
                .overlay(RoundedRectangle(cornerRadius: 7.5, style: .continuous).stroke(isDone || isCur ? color.opacity(0.34) : Theme.separator, lineWidth: 0.6))
            }
        }
    }

    private func relayFootnote(for job: CodexRelayJob, styleColor: Color) -> some View {
        let note: String = {
            if let reason = job.statusReason, !reason.isEmpty {
                return reason
            }
            switch job.phase {
            case .scheduled:
                let t = job.nextActionAt.map { CodexResumeAutomation.hourMinute(forEpoch: $0).hhmm } ?? ""
                return L("到点自动用目标账号启动，用尽后切去最早恢复的账号。")
                    .replacingOccurrences(of: "到点", with: t.isEmpty ? "到点" : "\(t) ")
            case .running:
                return L("正在盯梢：只要对话没停，绝不打断或切号。")
            case .waitingQuota:
                if let num = accountNumber(for: job.nextAccountId), let at = job.nextActionAt {
                    let hhmm = CodexResumeAutomation.hourMinute(forEpoch: at).hhmm
                    return L("已挑最早恢复的账号 %@，%@ 自动切号并续跑。", "\(num)", hhmm)
                }
                return L("正在等待最早恢复的账号，到点自动切号续跑。")
            case .waitingIdle:
                return L("检测到其它对话或终端任务忙碌，先等空闲再安全切号。")
            case .switching:
                return L("已确认无其它活跃任务，正安全同步项目并切换登录。")
            case .paused:
                return L("已手动暂停，不会自动切号。")
            case .completed:
                return L("已自动结束接力并退出防休眠。")
            case .stoppedError:
                return L("请检查账号额度或登录状态后再恢复接力。")
            }
        }()

        return HStack(alignment: .top, spacing: 5) {
            if job.phase.isActive && job.keepAwake {
                Text(L("已防休眠"))
                    .font(.system(size: Theme.fontSize(9), weight: .semibold))
                    .foregroundStyle(Color(light: Color(hex: 0x0B84A5), dark: Color(hex: 0x64D2FF)))
                    .padding(.horizontal, 5.5).padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.cyan.opacity(0.14)))
                    .fixedSize()
            }
            Text(note)
                .ink(10, (job.phase == .completed || job.phase == .stoppedError || job.phase == .paused) ? styleColor : Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private var newRelayCard: some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        let chosenThread = store.recentThreads.first { $0.id == selectedThreadId } ?? store.recentThreads.first
        let canStart = chosenThread != nil && relayParticipantIds.count >= 2
        let firstPreview = relayFirstTriggerPreview()

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(L("新建循环接力"))
                    .ink(11, Theme.tPrimary, weight: .semibold)
                Spacer(minLength: 4)
                Button { store.refresh() } label: {
                    Image(systemName: "arrow.clockwise")
                        .ink(9.5, Theme.tSecondary, weight: .semibold)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Theme.controlFill))
                }
                .buttonStyle(.plain)
                .tip(L("刷新对话列表"))

                if displayRelayJob != nil {
                    Button {
                        withAnimation(Motion.disclose(opening: false)) { showRelayFormWhenActive = false }
                    } label: {
                        Image(systemName: "xmark")
                            .ink(9, Theme.tSecondary, weight: .bold)
                            .frame(width: 20, height: 20)
                            .background(Circle().fill(Theme.controlFill))
                    }
                    .buttonStyle(.plain)
                    .tip(L("收起新建区"))
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 7.5)

            Rectangle().fill(Theme.separator).frame(height: 0.5)

            VStack(alignment: .leading, spacing: 10) {
                threadPickerSection

                Rectangle().fill(Theme.separator).frame(height: 0.5)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        stepHeader(number: "2", title: L("起跑方式"))
                        Spacer()
                        Text(firstPreview)
                            .font(.num(Theme.fontSize(10.5), .semibold))
                            .foregroundStyle(relayAccent)
                    }
                    relayStartModeRow
                    if relayStartMode == "timed" {
                        customTimePickerRow(time: $relayCustomTime)
                    }
                    relayPlanPreviewStrip
                }

                Rectangle().fill(Theme.separator).frame(height: 0.5)

                VStack(alignment: .leading, spacing: 6) {
                    stepHeader(number: "3", title: L("到点发送的消息"))
                    messageInputField(text: $relayMessageDraft) {
                        if canStart, let chosenThread {
                            commitStartRelay(thread: chosenThread)
                        }
                    }
                }

                Rectangle().fill(Theme.separator).frame(height: 0.5)

                VStack(alignment: .leading, spacing: 6) {
                    stepHeader(number: "4", title: L("接力规则"))
                    VStack(alignment: .leading, spacing: 8) {
                        if savedRelayAccounts.count <= 2 {
                            HStack(spacing: 6) {
                                Text(L("参与账号"))
                                    .ink(10, Theme.tSecondary, weight: .semibold)
                                Spacer(minLength: 4)
                                HStack(spacing: 5) {
                                    ForEach(savedRelayAccounts, id: \.accountId) { acct in
                                        relayParticipantChip(acct)
                                    }
                                }
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(L("参与账号"))
                                    .ink(10, Theme.tSecondary, weight: .semibold)
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 5, alignment: .leading)], alignment: .leading, spacing: 5) {
                                    ForEach(savedRelayAccounts, id: \.accountId) { acct in
                                        relayParticipantChip(acct)
                                    }
                                }
                            }
                        }

                        relayRuleControls(
                            triggerMode: $relayTriggerMode,
                            maxRounds: $relayMaxRounds,
                            keepAwake: $relayKeepAwake
                        )
                    }
                    .padding(.horizontal, 9.5).padding(.vertical, 8.5)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.controlFill.opacity(0.32)))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.separator, lineWidth: 0.6))
                }

                HStack(spacing: 6) {
                    Button {
                        withAnimation(Motion.disclose(opening: !showRelayHelp)) { showRelayHelp.toggle() }
                    } label: {
                        Text("?")
                            .ink(10, showRelayHelp ? Theme.tPrimary : Theme.tTertiary, weight: .bold)
                            .frame(width: 17, height: 17)
                            .background(Circle().fill(showRelayHelp ? Theme.controlFill : Color.clear))
                            .overlay(Circle().stroke(Theme.separator, lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    .tip(L("查看接力说明"))

                    Text(L("复用安全一键换号"))
                        .ink(10, Theme.tTertiary)
                    Spacer(minLength: 4)

                    Button {
                        guard let chosenThread else { return }
                        commitStartRelay(thread: chosenThread)
                    } label: {
                        Text(L("开启多账号自动接力"))
                            .font(.system(size: Theme.fontSize(10.5), weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 5.5)
                            .background(Capsule().fill(relayAccent))
                            .opacity(canStart ? 1 : 0.45)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canStart)
                }

                if showRelayHelp {
                    Text(L("撞限额后先确认本机没有其它活跃对话或终端任务，再自动切到最早恢复的账号重开桌面端并发送续跑消息。AI 正常做完或手动停止会自动收手。"))
                        .ink(10, Theme.tSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.controlFill.opacity(0.35)))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Theme.separator, lineWidth: 0.5))
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 10)
        }
        .background(shape.fill(Theme.cardFill))
        .overlay(shape.stroke(Theme.cardEdge, lineWidth: 0.75))
        .clipShape(shape)
    }

    private func relayParticipantChip(_ acct: CodexAccountReport) -> some View {
        let id = acct.accountId.lowercased()
        let selected = relayParticipantIds.contains(id)
        let lockedMin = selected && relayParticipantIds.count <= 2
        return Button {
            if selected {
                if relayParticipantIds.count > 2 {
                    relayParticipantIds.remove(id)
                }
            } else {
                relayParticipantIds.insert(id)
            }
        } label: {
            HStack(spacing: 4) {
                AccountBadge(number: acct.accountBadge, tint: selected ? relayAccent : Theme.tTertiary, size: 13)
                Text(acct.isSignedIn ? L("当前") : L("未登录"))
                    .font(.system(size: Theme.fontSize(9.5), weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? relayAccent : Theme.tSecondary)
            }
            .padding(.horizontal, 7).padding(.vertical, 3.5)
            .background(Capsule().fill(selected ? relayAccent.opacity(0.16) : Theme.controlFill))
            .overlay(Capsule().stroke(selected ? relayAccent.opacity(0.45) : Color.clear, lineWidth: 0.6))
            .opacity(lockedMin ? 0.78 : 1)
        }
        .buttonStyle(.plain)
        .tip(lockedMin ? L("循环接力至少需要保留 2 个账号") : L("点击选择或取消该账号"))
    }

    private var relayStartModeRow: some View {
        HStack(spacing: 5) {
            let nowSel = relayStartMode == "now"
            Button {
                relayStartMode = "now"
            } label: {
                Text(L("立即从当前号开始"))
                    .font(.system(size: Theme.fontSize(10), weight: nowSel ? .semibold : .medium))
                    .foregroundStyle(nowSel ? relayAccent : Theme.tSecondary)
                    .padding(.horizontal, 8.5).padding(.vertical, 4)
                    .background(Capsule().fill(nowSel ? relayAccent.opacity(0.16) : Theme.controlFill))
                    .overlay(Capsule().stroke(nowSel ? relayAccent.opacity(0.45) : Color.clear, lineWidth: 0.6))
            }
            .buttonStyle(.plain)

            let timedSel = relayStartMode == "timed"
            Button {
                if relayStartMode != "timed" {
                    let comps = Calendar.current.dateComponents([.hour, .minute], from: Date().addingTimeInterval(1800))
                    relayCustomTime = CodexResumeTime(hour: comps.hour ?? 1, minute: comps.minute ?? 0)
                }
                relayStartMode = "timed"
            } label: {
                Text(L("定时开始"))
                    .font(.system(size: Theme.fontSize(10), weight: timedSel ? .semibold : .medium))
                    .foregroundStyle(timedSel ? relayAccent : Theme.tSecondary)
                    .padding(.horizontal, 8.5).padding(.vertical, 4)
                    .background(Capsule().fill(timedSel ? relayAccent.opacity(0.16) : Theme.controlFill))
                    .overlay(Capsule().stroke(timedSel ? relayAccent.opacity(0.45) : Color.clear, lineWidth: 0.6))
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
        }
    }

    private var relayPlanPreviewStrip: some View {
        let participating = savedRelayAccounts.filter { relayParticipantIds.contains($0.accountId.lowercased()) }
        let liveAcct = participating.first { $0.isSignedIn } ?? participating.first
        let otherAcct = participating.first { $0.accountId.lowercased() != liveAcct?.accountId.lowercased() }
        let text: String = {
            guard let liveAcct, let otherAcct else {
                return L("请至少选择 2 个可用账号以开启循环接力。")
            }
            if relayStartMode == "timed" {
                return L("%@ 用账号 %@ 启动 → 用完自动切账号 %@ 循环", nextLabel(for: relayCustomTime), "\(liveAcct.accountBadge)", "\(otherAcct.accountBadge)")
            }
            let liveRemain = liveAcct.fiveHourPercent.map { max(0, Int((100 - $0).rounded())) }
            let liveUsable = liveAcct.fiveHourIsStale != true && (liveRemain ?? 0) >= 1
            let otherRemain = otherAcct.fiveHourPercent.map { max(0, Int((100 - $0).rounded())) }
            let otherUsable = otherAcct.fiveHourIsStale != true && (otherRemain ?? 0) >= 1
            let otherReset = otherResetLabel(accountNumber: otherAcct.accountBadge)

            if liveUsable, let liveRemain {
                if let otherReset, !otherUsable {
                    return L("1 分钟内用账号 %@ 开跑（剩 %@%%）→ 用完等 %@ 切账号 %@ 循环", "\(liveAcct.accountBadge)", "\(liveRemain)", otherReset, "\(otherAcct.accountBadge)")
                }
                return L("1 分钟内用账号 %@ 开跑（剩 %@%%）→ 用完切账号 %@ 循环", "\(liveAcct.accountBadge)", "\(liveRemain)", "\(otherAcct.accountBadge)")
            }
            if otherUsable {
                return L("账号 %@ 已满，将立即切至账号 %@ 开跑 → 用完切回账号 %@ 循环", "\(liveAcct.accountBadge)", "\(otherAcct.accountBadge)", "\(liveAcct.accountBadge)")
            }
            let now = Int(Date().timeIntervalSince1970)
            if let soonest = participating.compactMap({ a -> (badge: Int, reset: Int)? in
                guard let r = a.fiveHourResetTime, r > now else { return nil }
                return (a.accountBadge, r)
            }).min(by: { $0.reset < $1.reset }) {
                let hhmm = CodexResumeAutomation.hourMinute(forEpoch: ((soonest.reset / 60) + 1) * 60).hhmm
                return L("两号当前均已满，将等最早恢复的账号 %@（%@）启动 → 循环", "\(soonest.badge)", hhmm)
            }
            return L("开启后将优先从当前账号 %@ 开始，用尽后与账号 %@ 循环", "\(liveAcct.accountBadge)", "\(otherAcct.accountBadge)")
        }()

        return HStack(alignment: .top, spacing: 5) {
            Image(systemName: "arrow.2.squarepath")
                .font(.system(size: Theme.fontSize(9.5), weight: .semibold))
                .foregroundStyle(relayAccent)
                .padding(.top, 1.5)
            Text(text)
                .font(.num(Theme.fontSize(9.5)))
                .foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 7.5).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7.5, style: .continuous).fill(relayAccent.opacity(0.09)))
        .overlay(RoundedRectangle(cornerRadius: 7.5, style: .continuous).stroke(relayAccent.opacity(0.22), lineWidth: 0.5))
    }

    private func relayRuleControls(
        triggerMode: Binding<CodexRelayTriggerMode>,
        maxRounds: Binding<Int>,
        keepAwake: Binding<Bool>
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(L("接力条件"))
                    .ink(10, Theme.tSecondary, weight: .semibold)
                Spacer(minLength: 4)
                HStack(spacing: 2) {
                    compactSegOption(title: L("仅撞限额时"), selected: triggerMode.wrappedValue == .onLimitOnly) {
                        triggerMode.wrappedValue = .onLimitOnly
                    }
                    compactSegOption(title: L("每轮停下都接"), selected: triggerMode.wrappedValue == .everyTurnEnd) {
                        triggerMode.wrappedValue = .everyTurnEnd
                    }
                }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 7.5, style: .continuous).fill(Theme.controlFill.opacity(0.7)))
            }

            HStack(spacing: 6) {
                Text(L("安全上限"))
                    .ink(10, Theme.tSecondary, weight: .semibold)
                Spacer(minLength: 4)
                HStack(spacing: 2) {
                    ForEach([4, 6, 10, 0], id: \.self) { count in
                        compactSegOption(title: count == 0 ? L("不限") : L("%@ 轮", "\(count)"), selected: maxRounds.wrappedValue == count) {
                            maxRounds.wrappedValue = count
                        }
                    }
                }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 7.5, style: .continuous).fill(Theme.controlFill.opacity(0.7)))
            }

            Rectangle().fill(Theme.separator).frame(height: 0.5)

            HStack(spacing: 6) {
                Text(L("等待时防休眠（屏幕照常息屏）"))
                    .ink(10, Theme.tSecondary, weight: .medium)
                Spacer(minLength: 6)
                Toggle("", isOn: keepAwake)
                    .toggleStyle(PanelSwitchStyle(compact: true))
                    .labelsHidden()
                    .fixedSize()
            }
        }
    }

    private func compactSegOption(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.num(Theme.fontSize(9.5), selected ? .semibold : .medium))
                .foregroundStyle(selected ? Theme.tPrimary : Theme.tSecondary)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5.5, style: .continuous).fill(selected ? Color(light: .white, dark: Color.white.opacity(0.22)) : Color.clear))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 共用子部件

    private var threadPickerSection: some View {
        let visibleThreads = showAllThreads ? store.recentThreads : Array(store.recentThreads.prefix(3))
        let chosenThread = store.recentThreads.first { $0.id == selectedThreadId } ?? store.recentThreads.first
        let hiddenCount = max(0, store.recentThreads.count - 3)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                stepHeader(number: "1", title: L("选对话"))
                Spacer()
                if !store.recentThreads.isEmpty {
                    Text(L("本机最近 %@ 条", "\(store.recentThreads.count)"))
                        .font(.num(Theme.fontSize(10)))
                        .foregroundStyle(Theme.tTertiary)
                }
            }
            if store.recentThreads.isEmpty {
                Text(L("暂未读到本机 Codex 对话"))
                    .ink(10.5, Theme.tTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.controlFill.opacity(0.28)))
            } else {
                let listShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                VStack(spacing: 0) {
                    ForEach(Array(visibleThreads.enumerated()), id: \.element.id) { index, thread in
                        if index > 0 {
                            Rectangle().fill(Theme.separator).frame(height: 0.5)
                        }
                        let isSelected = (chosenThread?.id == thread.id)
                        Button { selectedThreadId = thread.id } label: {
                            HStack(spacing: 8) {
                                ZStack {
                                    Circle()
                                        .strokeBorder(isSelected ? Theme.codex : Theme.tTertiary, lineWidth: 1.4)
                                        .frame(width: 13, height: 13)
                                    if isSelected {
                                        Circle().fill(Theme.codex).frame(width: 13, height: 13)
                                        Circle().fill(.white).frame(width: 5, height: 5)
                                    }
                                }
                                VStack(alignment: .leading, spacing: 1.5) {
                                    Text(thread.title)
                                        .ink(11, Theme.tPrimary, weight: .semibold)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Text("\(thread.projectName) · \(relativeTimeLabel(thread.updatedAt))")
                                        .font(.num(Theme.fontSize(9.5)))
                                        .foregroundStyle(Theme.tTertiary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 9).padding(.vertical, 7.5)
                            .background(isSelected ? Theme.codex.opacity(0.16) : Color.clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    if hiddenCount > 0 {
                        Rectangle().fill(Theme.separator).frame(height: 0.5)
                        Button {
                            withAnimation(Motion.disclose(opening: !showAllThreads)) { showAllThreads.toggle() }
                        } label: {
                            HStack(spacing: 4) {
                                Text(showAllThreads ? L("收起多余对话") : L("展开更多对话（还有 %@ 条）", "\(hiddenCount)"))
                                    .font(.num(Theme.fontSize(10.5), .medium))
                                Image(systemName: "chevron.down")
                                    .font(.system(size: Theme.fontSize(9), weight: .semibold))
                                    .rotationEffect(.degrees(showAllThreads ? 180 : 0))
                            }
                            .foregroundStyle(Theme.tSecondary)
                            .frame(maxWidth: .infinity, minHeight: 29)
                            .background(Theme.controlFill.opacity(0.25))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .background(listShape.fill(Theme.controlFill.opacity(0.32)))
                .overlay(listShape.stroke(Theme.separator, lineWidth: 0.6))
                .clipShape(listShape)
            }
        }
    }

    private func autoSwitchHint(number: Int) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: Theme.fontSize(9.5)))
            Text(L("到点前将自动切至账号 %@ 再发送", "\(number)"))
                .font(.system(size: Theme.fontSize(10), weight: .medium))
            Spacer(minLength: 0)
        }
        .foregroundStyle(Theme.codex)
        .padding(.horizontal, 7.5).padding(.vertical, 4.5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.codex.opacity(0.12)))
    }

    private func beginEditing(_ task: CodexResumeTask) {
        editingTaskId = task.id
        let t = CodexResumeTime(hour: task.hour, minute: task.minute)
        editCustomTime = t
        if let matched = presets.first(where: { $0.time == t }) {
            editPresetId = matched.id
        } else {
            editPresetId = "custom"
        }
        editMessageDraft = task.prompt
    }

    private func messageInputField(text: Binding<String>, onSubmit: (() -> Void)? = nil) -> some View {
        let placeholder = L("留空默认发送「继续任务」")
        let fontSize = Theme.fontSize(11.5)
        return Group {
            if RenderMode.offscreen {
                Text(text.wrappedValue.isEmpty ? placeholder : text.wrappedValue)
                    .font(.system(size: fontSize))
                    .foregroundStyle(text.wrappedValue.isEmpty ? Theme.tTertiary : Theme.tPrimary)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ZStack(alignment: .topLeading) {
                    ResumeMessageTextView(text: text, fontSize: fontSize, onSubmit: onSubmit)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if text.wrappedValue.isEmpty {
                        Text(placeholder)
                            .font(.system(size: fontSize))
                            .foregroundStyle(Theme.tTertiary)
                            .padding(.top, 2)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.controlFill.opacity(0.42)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Theme.separator, lineWidth: 0.6))
    }

    private func stepHeader(number: String, title: String) -> some View {
        HStack(spacing: 5) {
            Text(number)
                .font(.num(Theme.fontSize(9), .bold))
                .foregroundStyle(Theme.tSecondary)
                .frame(width: 14, height: 14)
                .background(Circle().fill(Theme.controlFill))
            Text(title)
                .ink(10.5, Theme.tSecondary, weight: .semibold)
        }
    }

    private func presetButtonsRow(selectedId: Binding<String>, custom: Binding<CodexResumeTime>) -> some View {
        let compact = presets.count >= 3
        return HStack(spacing: 5) {
            ForEach(presets.prefix(3)) { preset in
                let isSelected = selectedId.wrappedValue == preset.id
                Button {
                    selectedId.wrappedValue = preset.id
                    custom.wrappedValue = preset.time
                } label: {
                    HStack(spacing: 4) {
                        if let badge = preset.badgeNumber {
                            AccountBadge(number: badge, tint: Theme.codex, size: 13)
                        }
                        Text(compact ? preset.time.hhmm : L("恢复 %@", preset.time.hhmm))
                            .font(.num(Theme.fontSize(10), isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? Theme.codex : Theme.tSecondary)
                    }
                    .padding(.horizontal, compact ? 7 : 7.5).padding(.vertical, 4)
                    .background(Capsule().fill(isSelected ? Theme.codex.opacity(0.16) : Theme.controlFill))
                    .overlay(Capsule().stroke(isSelected ? Theme.codex.opacity(0.45) : Color.clear, lineWidth: 0.6))
                }
                .buttonStyle(.plain)
            }
            let customSelected = selectedId.wrappedValue == "custom" || presets.isEmpty || !presets.prefix(3).contains(where: { $0.id == selectedId.wrappedValue })
            Button {
                selectedId.wrappedValue = "custom"
            } label: {
                Text(L("自定义"))
                    .font(.system(size: Theme.fontSize(10), weight: customSelected ? .semibold : .medium))
                    .foregroundStyle(customSelected ? Theme.codex : Theme.tSecondary)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(customSelected ? Theme.codex.opacity(0.16) : Theme.controlFill))
                    .overlay(Capsule().stroke(customSelected ? Theme.codex.opacity(0.45) : Color.clear, lineWidth: 0.6))
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
        }
    }

    private func customTimePickerRow(time: Binding<CodexResumeTime>) -> some View {
        let dateBinding = Binding<Date>(
            get: {
                let cal = Calendar.current
                var comps = cal.dateComponents([.year, .month, .day], from: Date())
                comps.hour = time.wrappedValue.hour
                comps.minute = time.wrappedValue.minute
                return cal.date(from: comps) ?? Date()
            },
            set: { newDate in
                let comps = Calendar.current.dateComponents([.hour, .minute], from: newDate)
                time.wrappedValue = CodexResumeTime(hour: comps.hour ?? 0, minute: comps.minute ?? 0)
            }
        )
        return HStack(spacing: 6) {
            DatePicker("", selection: dateBinding, displayedComponents: .hourAndMinute)
                .datePickerStyle(.stepperField)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            Button { time.wrappedValue = time.wrappedValue.adding(minutes: 1) } label: {
                Text(L("+1分"))
                    .font(.num(Theme.fontSize(10), .semibold))
                    .foregroundStyle(Theme.tSecondary)
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.controlFill))
            }
            .buttonStyle(.plain)
            Button { time.wrappedValue = time.wrappedValue.adding(minutes: 5) } label: {
                Text(L("+5分"))
                    .font(.num(Theme.fontSize(10), .semibold))
                    .foregroundStyle(Theme.tSecondary)
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.controlFill))
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
        }
    }

    private func statusStrip(text: String, color: Color, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: Theme.fontSize(10)))
                .foregroundStyle(color)
            Text(text)
                .ink(10, color)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(color.opacity(0.10)))
    }

    // MARK: - 状态与辅助函数

    private struct RelayPhaseStyle {
        var color: Color
        func chipText(roundLabel: String) -> String { roundLabel }
        func rightText(for job: CodexRelayJob, accounts: [CodexAccountReport]) -> String {
            switch job.phase {
            case .scheduled: return job.triggerMode == .onLimitOnly ? L("仅撞限额") : L("每轮接力")
            case .running:
                let n = accounts.first { $0.accountId.lowercased() == job.currentAccountId }?.accountBadge ?? 1
                return L("账号 %@ 执行中", "\(n)")
            case .waitingQuota: return L("等最早恢复")
            case .waitingIdle: return L("等本机空闲")
            case .switching: return L("安全切号中")
            case .paused: return L("已暂停")
            case .completed: return L("已发通知")
            case .stoppedError: return L("需你处理")
            }
        }
    }

    private func relayStyle(for phase: CodexRelayPhase) -> RelayPhaseStyle {
        switch phase {
        case .scheduled: return RelayPhaseStyle(color: Theme.codex)
        case .running: return RelayPhaseStyle(color: Theme.okGreen)
        case .waitingQuota: return RelayPhaseStyle(color: relayAccent)
        case .waitingIdle, .switching, .paused: return RelayPhaseStyle(color: Theme.warnOrange)
        case .completed: return RelayPhaseStyle(color: Theme.okGreen)
        case .stoppedError: return RelayPhaseStyle(color: Theme.warnRed)
        }
    }

    private func relayStatusPillText(for job: CodexRelayJob) -> String {
        switch job.phase {
        case .scheduled:
            let hhmm = job.nextActionAt.map { CodexResumeAutomation.hourMinute(forEpoch: $0).hhmm } ?? ""
            return L("首轮 %@", hhmm)
        case .running:
            let n = accountNumber(for: job.currentAccountId) ?? 1
            return L("账号 %@ 运行中", "\(n)")
        case .waitingQuota:
            let n = accountNumber(for: job.nextAccountId) ?? 2
            let hhmm = job.nextActionAt.map { CodexResumeAutomation.hourMinute(forEpoch: $0).hhmm } ?? ""
            return L("等 %@ 号 %@", "\(n)", hhmm)
        case .waitingIdle:
            return L("等空闲切号")
        case .switching:
            let n = accountNumber(for: job.nextAccountId) ?? 2
            return L("正切往 %@ 号", "\(n)")
        case .paused:
            return L("已暂停")
        case .completed:
            return L("已完成收手")
        case .stoppedError:
            return L("异常暂停")
        }
    }

    private func relaySummaryInfo(for job: CodexRelayJob) -> (color: Color, text: String) {
        let style = relayStyle(for: job.phase)
        let round: String = job.isUnlimitedRounds
            ? L("第 %@ 轮", "\(max(1, job.completedRounds + (job.phase == .running ? 1 : 0)))")
            : "\(job.completedRounds + (job.phase == .running ? 1 : 0))/\(job.maxRounds)"
        switch job.phase {
        case .scheduled:
            let hhmm = job.nextActionAt.map { CodexResumeAutomation.hourMinute(forEpoch: $0).hhmm } ?? ""
            if job.isUnlimitedRounds && job.completedRounds == 0 {
                return (style.color, L("接力 · %@", hhmm))
            }
            return (style.color, L("接力 %@ · %@", round, hhmm))
        case .running:
            let n = accountNumber(for: job.currentAccountId) ?? 1
            return (style.color, L("接力 %@ · %@ 号运行中", round, "\(n)"))
        case .waitingQuota:
            let n = accountNumber(for: job.nextAccountId) ?? 2
            let hhmm = job.nextActionAt.map { CodexResumeAutomation.hourMinute(forEpoch: $0).hhmm } ?? ""
            return (style.color, L("接力 %@ · 等 %@ 号 %@", round, "\(n)", hhmm))
        case .waitingIdle:
            return (style.color, L("接力 %@ · 等空闲", round))
        case .switching:
            let n = accountNumber(for: job.nextAccountId) ?? 2
            return (style.color, L("正切往 %@ 号…", "\(n)"))
        case .paused:
            return (style.color, L("已暂停接力"))
        case .completed:
            return (style.color, L("已完成收手"))
        case .stoppedError:
            return (style.color, L("异常已暂停"))
        }
    }

    private func accountNumber(for accountId: String?) -> Int? {
        guard let id = accountId?.lowercased() else { return nil }
        return accounts.first { $0.accountId.lowercased() == id }?.accountBadge
    }

    private func otherAccountNumber(for job: CodexRelayJob, excluding num: Int) -> Int {
        let curId = accounts.first { $0.accountBadge == num }?.accountId.lowercased()
        if let otherId = job.otherParticipantAccountId(excluding: curId),
           let n = accountNumber(for: otherId), n != num {
            return n
        }
        return accounts.first { $0.accountBadge != num }?.accountBadge ?? (num == 1 ? 2 : 1)
    }

    private func otherResetLabel(accountNumber num: Int) -> String? {
        guard let acct = accounts.first(where: { $0.accountBadge == num }),
              let reset = acct.fiveHourResetTime,
              let rec = CodexResumeAutomation.recommendedTime(resetEpoch: reset) else {
            return nil
        }
        return rec.hhmm
    }

    private func autoSwitchTarget(forPresetId presetId: String) -> (accountId: String, number: Int)? {
        guard let preset = presets.first(where: { $0.id == presetId }),
              !preset.isSignedIn,
              let accountId = preset.accountId,
              let badge = preset.badgeNumber,
              codexSync.hasSlice(forAccountId: accountId) else {
            return nil
        }
        return (accountId, badge)
    }

    private func syncDefaultRelayParticipants(validIds overrideIds: Set<String>? = nil) {
        let validIds = overrideIds ?? Set(savedRelayAccounts.map { $0.accountId.lowercased() })
        relayParticipantIds = relayParticipantIds.intersection(validIds)
        if relayParticipantIds.count < 2 {
            relayParticipantIds = validIds
        }
    }

    private func relayFirstTriggerPreview() -> String {
        if relayStartMode == "now" {
            return L("从当前号开跑")
        }
        return nextLabel(for: relayCustomTime)
    }

    private func commitStartRelay(thread: CodexLocalThread) {
        let firstEpoch: Int?
        let firstAccountId: String?
        if relayStartMode == "now" {
            firstEpoch = nil
            firstAccountId = nil
        } else {
            let live = savedRelayAccounts.first { $0.isSignedIn }
            firstEpoch = CodexResumeStore.nextEpoch(hour: relayCustomTime.hour, minute: relayCustomTime.minute)
            firstAccountId = live?.accountId
        }
        relay.startRelay(
            thread: thread,
            firstTriggerEpoch: firstEpoch,
            firstAccountId: firstAccountId,
            prompt: relayMessageDraft,
            participantAccountIds: Array(relayParticipantIds),
            triggerMode: relayTriggerMode,
            maxRounds: relayMaxRounds,
            keepAwake: relayKeepAwake
        )
        if relay.errorText == nil {
            showRelayFormWhenActive = false
        }
    }

    private func syncDefaultPresetIfNeeded(presets: [CodexResumePreset], preferredPresetId: String?) {
        if let preferred = preferredPresetId, let matched = presets.first(where: { $0.id == preferred }) {
            selectedPresetId = matched.id
            customTime = matched.time
        } else if let first = presets.first {
            selectedPresetId = first.id
            customTime = first.time
        } else {
            selectedPresetId = "custom"
            let nowComps = Calendar.current.dateComponents([.hour, .minute], from: Date().addingTimeInterval(3600))
            customTime = CodexResumeTime(hour: nowComps.hour ?? 1, minute: nowComps.minute ?? 0)
        }
    }

    private func resolvedTime(presetId: String, custom: CodexResumeTime) -> CodexResumeTime {
        if let matched = presets.first(where: { $0.id == presetId }) {
            return matched.time
        }
        return custom
    }

    private func nextLabel(for time: CodexResumeTime) -> String {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: Date())
        let nowMinutes = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        let targetMinutes = time.hour * 60 + time.minute
        return targetMinutes > nowMinutes ? L("今天 %@", time.hhmm) : L("明天 %@", time.hhmm)
    }

    private func relativeTimeLabel(_ epoch: Int) -> String {
        guard epoch > 0 else { return L("最近") }
        let delta = max(0, Int(Date().timeIntervalSince1970) - epoch)
        if delta < 60 { return L("刚刚") }
        if delta < 3600 { return L("%@分钟前", "\(delta / 60)") }
        if delta < 86400 { return L("%@小时前", "\(delta / 3600)") }
        return Fmt.resetStamp(epoch)
    }
}

// MARK: - 原生多行编辑器（直接按 Enter 换行，⌘Enter 保存，纯文本粘贴）

private final class ResumeEditableTextView: NSTextView {
    var onSubmit: (() -> Void)?

    override func paste(_ sender: Any?) {
        pasteAsPlainText(sender)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if !hasMarkedText(), (event.keyCode == 36 || event.keyCode == 76), flags == .command {
            onSubmit?()
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        window?.cancelOperation(sender)
    }
}

private struct ResumeMessageTextView: NSViewRepresentable {
    @Binding var text: String
    let fontSize: CGFloat
    var onSubmit: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        let textView = ResumeEditableTextView(frame: .zero)
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isEditable = true
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.usesFindPanel = false
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.font = .systemFont(ofSize: fontSize)
        textView.textColor = NSColor(Theme.tPrimary)
        textView.insertionPointColor = NSColor(Theme.tPrimary)
        textView.onSubmit = onSubmit
        textView.string = text

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? ResumeEditableTextView else { return }
        let desiredFont = NSFont.systemFont(ofSize: fontSize)
        if textView.font != desiredFont {
            textView.font = desiredFont
        }
        textView.textColor = NSColor(Theme.tPrimary)
        textView.insertionPointColor = NSColor(Theme.tPrimary)
        textView.onSubmit = onSubmit
        if textView.string != text && !textView.hasMarkedText() {
            textView.string = text
            scrollView.invalidateIntrinsicContentSize()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scrollView: NSScrollView, context: Context) -> CGSize? {
        guard let textView = scrollView.documentView as? NSTextView,
              let container = textView.textContainer,
              let layoutManager = textView.layoutManager else {
            return nil
        }
        let targetWidth = max(60, proposal.width ?? scrollView.bounds.width)
        let font = textView.font ?? NSFont.systemFont(ofSize: fontSize)
        let lineHeight = max(14, ceil(font.ascender - font.descender + font.leading))
        let verticalInset = textView.textContainerInset.height * 2
        let minHeight = lineHeight + verticalInset
        let maxHeight = lineHeight * 5 + verticalInset

        container.containerSize = NSSize(width: targetWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        var measured = ceil(layoutManager.usedRect(for: container).height) + verticalInset
        if textView.string.isEmpty {
            measured = minHeight
        }
        let clamped = min(maxHeight, max(minHeight, measured))
        return CGSize(width: targetWidth, height: clamped)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ResumeMessageTextView

        init(parent: ResumeMessageTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let value = textView.string
            if parent.text != value {
                parent.text = value
            }
            textView.enclosingScrollView?.invalidateIntrinsicContentSize()
        }
    }
}
