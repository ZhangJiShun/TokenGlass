import AppKit
import Foundation
import SQLite3
import SwiftUI
import TokeiUpdateSecurity

// 「账号」页：Codex（ChatGPT 桌面端 `com.openai.codex` + CLI）多账号热切。
// - 一键换号：检测无活跃终端 CLI 会话 → 优雅退出桌面端并等后台 app-server 落盘 →
//   备份并把当前最新 auth.json 回存切片仓 → 写入目标账号 auth.json + 桥接本地工作区/项目/侧边栏 → 按原路径重开。
// - 添加第二个账号 / 重新登录：全程不调 `codex logout`（不撤销服务端登录），先保底保存当前号，再移走本地 auth.json 打开登录页。

struct CodexSwitchTarget: Equatable {
    var number: Int
    var accountId: String
    var email: String?
}

@MainActor
final class CodexAccountSync: ObservableObject {
    static let shared = CodexAccountSync()

    nonisolated static let desktopBundleID = "com.openai.codex"

    enum RunMode: Equatable {
        case switchAccount(targetNumber: Int)
        case prepareCapture(targetNumber: Int?)
        case finishCapture(targetNumber: Int?)
        case restoreAfterCancel
    }

    enum Phase: Equatable {
        case idle
        case running(mode: RunMode, step: Int)
        case awaitingLogin(
            targetNumber: Int?,
            targetAccountId: String?,
            targetEmail: String?,
            previousAccountId: String?,
            previousOwnerHash: String?,
            backupPath: String?,
            notice: String?
        )
        case blocked(String)
        case done(summary: String, detail: String, backup: String?)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var savedSlices: [String: CodexAuthSliceMeta] = [:]
    @Published private(set) var activeAccountId: String?
    @Published private(set) var localSessionCount: Int?
    @Published private(set) var standaloneCLICount: Int = 0
    @Published private(set) var standaloneCLICheckFailed: Bool = false

    var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    var isBusy: Bool {
        switch phase {
        case .running, .awaitingLogin: return true
        default: return false
        }
    }

    init() {
        self.savedSlices = CodexAuthSwitcher.listSlices()
        self.activeAccountId = CodexAuthSwitcher.inspectCurrentAuth()?.accountId
        self.localSessionCount = Self.readLocalSessionCount()
    }

    func hasSlice(forAccountId accountId: String) -> Bool {
        guard let norm = CodexAuthSwitcher.normalizedId(accountId) else { return false }
        return savedSlices[norm] != nil
    }

    func refresh() {
        guard !isRunning else { return }
        Task {
            let snap = await Self.inspectLocalState()
            savedSlices = snap.slices
            activeAccountId = snap.activeAccountId
            localSessionCount = snap.sessionCount
            standaloneCLICheckFailed = (snap.standaloneCLI == nil)
            standaloneCLICount = snap.standaloneCLI ?? 0
        }
    }

    func recheckCLIAndReset() {
        Task {
            let count = await Self.checkStandaloneCLI()
            if let count {
                standaloneCLICheckFailed = false
                standaloneCLICount = count
                if count == 0 {
                    phase = .idle
                } else {
                    phase = .blocked(L("仍检测到 %@ 个终端 codex 会话正在运行，请先退出或等待结束。", "\(count)"))
                }
            } else {
                standaloneCLICheckFailed = true
                standaloneCLICount = 0
                phase = .blocked(L("无法确认当前是否有终端 codex 会话在运行，为安全起见已暂停切号；请稍后重试。"))
            }
        }
    }

    // MARK: - 1. 一键热切

    func startSwitch(to target: CodexSwitchTarget, onCompleted: @escaping () -> Void = {}) {
        guard !isBusy else { return }
        guard let targetId = CodexAuthSwitcher.normalizedId(target.accountId), savedSlices[targetId] != nil else {
            phase = .failed(L("尚未保存账号 %@ 的登录状态，请先添加并登录。", "\(target.number)"))
            return
        }
        if CodexAuthSwitcher.usesKeyringAuthStore() {
            phase = .failed(CodexSwitchError.unsupportedKeyringMode.localizedDescriptionZh)
            return
        }
        if let provider = CodexAuthSwitcher.thirdPartyModelProvider() {
            phase = .failed(CodexSwitchError.thirdPartyProviderActive(provider).localizedDescriptionZh)
            return
        }
        let mode = RunMode.switchAccount(targetNumber: target.number)
        // 在任何 await 前同步占位，防止手动与自动切号发生 TOCTOU 并发进入。
        phase = .running(mode: mode, step: 0)
        Task {
            let cliCount = await Self.checkStandaloneCLI()
            guard let cliCount else {
                standaloneCLICheckFailed = true
                standaloneCLICount = 0
                phase = .blocked(L("无法确认当前是否有终端 codex 会话在运行，为安全起见已暂停切号；请稍后重试。"))
                return
            }
            standaloneCLICheckFailed = false
            standaloneCLICount = cliCount
            if cliCount > 0 {
                phase = .blocked(L("检测到终端里有 %@ 个正在运行的 codex 会话，请先退出或等待结束再切号，避免并发写坏登录文件。", "\(cliCount)"))
                return
            }

            let quit = await quitDesktopGracefully()
            guard quit.ok else {
                phase = .failed(quit.error ?? L("无法退出 ChatGPT / Codex 桌面端，已停止；未改动任何文件。"))
                return
            }

            phase = .running(mode: mode, step: 1)
            let prepResult = await Self.backupAndSaveActive()
            guard case .success(let prep) = prepResult else {
                if case .failure(let msg) = prepResult { phase = .failed(msg) }
                await Self.reopenDesktop(wasRunning: quit.wasRunning, bundlePath: quit.bundlePath)
                return
            }

            phase = .running(mode: mode, step: 2)
            let swapResult = await Self.performHotSwap(
                targetAccountId: targetId,
                fromOwner: prep.ownerHash,
                backupURL: prep.backupURL
            )
            switch swapResult {
            case .alreadyTarget:
                phase = .running(mode: mode, step: 3)
                await Self.reopenDesktop(wasRunning: quit.wasRunning, bundlePath: quit.bundlePath)
                await finishAndRefresh(
                    activeAccountId: targetId,
                    summary: L("当前已经是账号 %@", "\(target.number)"),
                    detail: L("已更新本地登录文件并重新打开桌面端。"),
                    backup: prep.backupURL.path,
                    onCompleted: onCompleted
                )
            case .switched(let bridgedKeys):
                phase = .running(mode: mode, step: 3)
                await Self.reopenDesktop(wasRunning: quit.wasRunning, bundlePath: quit.bundlePath)
                let summary = bridgedKeys > 0
                    ? L("已一键切换到账号 %@（本地会话与项目分组已同步）", "\(target.number)")
                    : L("已一键切换到账号 %@（本地会话已保留）", "\(target.number)")
                let detail = L("桌面端已按原路径重新打开，TokenGlass 会在几秒内自动刷新额度与自动唤醒状态。")
                await finishAndRefresh(
                    activeAccountId: targetId,
                    summary: summary,
                    detail: detail,
                    backup: prep.backupURL.path,
                    onCompleted: onCompleted
                )
            case .failed(let msg):
                await Self.reopenDesktop(wasRunning: quit.wasRunning, bundlePath: quit.bundlePath)
                phase = .failed(msg)
            }
        }
    }

    // MARK: - 1b. 自动接力专用安全热切（与手动一键换号共用 phase 互斥与全部安全护栏）

    enum AutomatedSwitchOutcome: Equatable, Sendable {
        case switched
        case alreadyTarget
        case busy
        case blockedCLI(Int)
        case failed(String)
    }

    func performAutomatedSwitch(
        to target: CodexSwitchTarget,
        forceOpenDesktop: Bool = true,
        onStep: @escaping @MainActor (Int) -> Void = { _ in },
        onCompleted: @escaping () -> Void = {}
    ) async -> AutomatedSwitchOutcome {
        guard !isBusy else { return .busy }
        guard let targetId = CodexAuthSwitcher.normalizedId(target.accountId), savedSlices[targetId] != nil else {
            return .failed(L("尚未保存账号 %@ 的登录状态，请先添加并登录。", "\(target.number)"))
        }
        if CodexAuthSwitcher.usesKeyringAuthStore() {
            return .failed(CodexSwitchError.unsupportedKeyringMode.localizedDescriptionZh)
        }
        if let provider = CodexAuthSwitcher.thirdPartyModelProvider() {
            return .failed(CodexSwitchError.thirdPartyProviderActive(provider).localizedDescriptionZh)
        }

        let mode = RunMode.switchAccount(targetNumber: target.number)
        // 在任何 await 前同步占位，防止与手动操作并发进入。
        phase = .running(mode: mode, step: 0)
        onStep(0)

        let cliCount = await Self.checkStandaloneCLI()
        if Task.isCancelled {
            phase = .idle
            return .busy
        }
        guard let cliCount else {
            standaloneCLICheckFailed = true
            standaloneCLICount = 0
            phase = .idle
            return .failed(L("无法确认当前是否有终端 codex 会话在运行，为安全起见已暂停切号；稍后将自动重试。"))
        }
        standaloneCLICheckFailed = false
        standaloneCLICount = cliCount
        if cliCount > 0 {
            phase = .idle
            return .blockedCLI(cliCount)
        }

        let quit = await quitDesktopGracefully()
        if Task.isCancelled {
            phase = .idle
            return .busy
        }
        guard quit.ok else {
            let err = quit.error ?? L("无法退出 ChatGPT / Codex 桌面端，已停止；未改动任何文件。")
            phase = .idle
            return .failed(err)
        }

        phase = .running(mode: mode, step: 1)
        onStep(1)
        let bundlePath = quit.bundlePath ?? Self.detectDesktopAppBundlePath()
        let shouldReopen = forceOpenDesktop || quit.wasRunning
        let prepResult = await Self.backupAndSaveActive()
        guard case .success(let prep) = prepResult else {
            let msg: String
            if case .failure(let m) = prepResult { msg = m } else { msg = L("备份当前登录状态失败") }
            await Self.reopenDesktop(wasRunning: shouldReopen, bundlePath: bundlePath)
            phase = .idle
            return .failed(msg)
        }

        phase = .running(mode: mode, step: 2)
        let swapResult = await Self.performHotSwap(
            targetAccountId: targetId,
            fromOwner: prep.ownerHash,
            backupURL: prep.backupURL
        )
        switch swapResult {
        case .alreadyTarget:
            phase = .running(mode: mode, step: 3)
            onStep(2)
            await Self.reopenDesktop(wasRunning: shouldReopen, bundlePath: bundlePath)
            await finishAndRefresh(
                activeAccountId: targetId,
                summary: L("当前已经是账号 %@", "\(target.number)"),
                detail: L("已更新本地登录文件并重新打开桌面端。"),
                backup: prep.backupURL.path,
                onCompleted: onCompleted
            )
            phase = .idle
            return .alreadyTarget
        case .switched(let bridgedKeys):
            phase = .running(mode: mode, step: 3)
            onStep(2)
            await Self.reopenDesktop(wasRunning: shouldReopen, bundlePath: bundlePath)
            let summary = bridgedKeys > 0
                ? L("已自动切换到账号 %@（本地会话与项目分组已同步）", "\(target.number)")
                : L("已自动切换到账号 %@（本地会话已保留）", "\(target.number)")
            let detail = L("桌面端已按原路径重新打开，TokenGlass 正在衔接自动续跑。")
            await finishAndRefresh(
                activeAccountId: targetId,
                summary: summary,
                detail: detail,
                backup: prep.backupURL.path,
                onCompleted: onCompleted
            )
            phase = .idle
            return .switched
        case .failed(let msg):
            await Self.reopenDesktop(wasRunning: shouldReopen, bundlePath: bundlePath)
            phase = .idle
            return .failed(msg)
        }
    }

    // MARK: - 2. 首次添加 / 重新登录（全程不调 codex logout）

    func startPrepareCapture(for target: CodexSwitchTarget?) {
        guard !isBusy else { return }
        if CodexAuthSwitcher.usesKeyringAuthStore() {
            phase = .failed(CodexSwitchError.unsupportedKeyringMode.localizedDescriptionZh)
            return
        }
        if let provider = CodexAuthSwitcher.thirdPartyModelProvider() {
            phase = .failed(CodexSwitchError.thirdPartyProviderActive(provider).localizedDescriptionZh)
            return
        }
        let mode = RunMode.prepareCapture(targetNumber: target?.number)
        // 在任何 await 前同步占位，防止与自动接力切号并发进入。
        phase = .running(mode: mode, step: 0)
        Task {
            let cliCount = await Self.checkStandaloneCLI()
            guard let cliCount else {
                standaloneCLICheckFailed = true
                standaloneCLICount = 0
                phase = .blocked(L("无法确认当前是否有终端 codex 会话在运行，为安全起见已暂停操作；请稍后重试。"))
                return
            }
            standaloneCLICheckFailed = false
            standaloneCLICount = cliCount
            if cliCount > 0 {
                phase = .blocked(L("检测到终端里有 %@ 个正在运行的 codex 会话，请先退出或等待结束再继续。", "\(cliCount)"))
                return
            }

            let quit = await quitDesktopGracefully()
            guard quit.ok else {
                phase = .failed(quit.error ?? L("无法退出 ChatGPT / Codex 桌面端，已停止；未改动任何文件。"))
                return
            }

            phase = .running(mode: mode, step: 1)
            let prep = await Self.prepareLocalCapture()
            guard case .success(let info) = prep else {
                if case .failure(let msg) = prep { phase = .failed(msg) }
                await Self.reopenDesktop(wasRunning: quit.wasRunning, bundlePath: quit.bundlePath)
                return
            }

            phase = .running(mode: mode, step: 2)
            let appToOpen = quit.bundlePath ?? Self.detectDesktopAppBundlePath()
            if let appToOpen {
                _ = await Self.run("/usr/bin/open", ["-a", appToOpen])
            }
            await reloadLocalState()
            phase = .awaitingLogin(
                targetNumber: target?.number,
                targetAccountId: target?.accountId,
                targetEmail: target?.email,
                previousAccountId: info.savedAccountId,
                previousOwnerHash: info.previousOwnerHash,
                backupPath: info.backupURL.path,
                notice: nil
            )
        }
    }

    func finishCapture(onCompleted: @escaping () -> Void = {}) {
        guard case .awaitingLogin(let targetNumber, let targetAccountId, let targetEmail, let previousId, let previousOwner, let backupPath, _) = phase else {
            return
        }
        let mode = RunMode.finishCapture(targetNumber: targetNumber)
        Task {
            phase = .running(mode: mode, step: 0)
            let quit = await quitDesktopGracefully()
            guard quit.ok else {
                phase = .failed(quit.error ?? L("无法退出 ChatGPT / Codex 桌面端，请手动退出后再点保存。"))
                return
            }

            phase = .running(mode: mode, step: 1)
            let saved = await Self.captureSignedInAccount(
                targetNumber: targetNumber,
                targetAccountId: targetAccountId,
                targetEmail: targetEmail,
                previousAccountId: previousId,
                previousOwnerHash: previousOwner,
                backupPath: backupPath
            )
            switch saved {
            case .notReady(let hint):
                let appToOpen = quit.bundlePath ?? Self.detectDesktopAppBundlePath()
                if let appToOpen { _ = await Self.run("/usr/bin/open", ["-a", appToOpen]) }
                phase = .awaitingLogin(
                    targetNumber: targetNumber,
                    targetAccountId: targetAccountId,
                    targetEmail: targetEmail,
                    previousAccountId: previousId,
                    previousOwnerHash: previousOwner,
                    backupPath: backupPath,
                    notice: hint
                )
            case .failed(let msg):
                let appToOpen = quit.bundlePath ?? Self.detectDesktopAppBundlePath()
                if let appToOpen { _ = await Self.run("/usr/bin/open", ["-a", appToOpen]) }
                phase = .failed(msg)
            case .saved(let meta, let bridgedKeys):
                phase = .running(mode: mode, step: 2)
                await Self.reopenDesktop(wasRunning: true, bundlePath: quit.bundlePath ?? Self.detectDesktopAppBundlePath())
                let label = targetNumber.map { L("账号 %@", "\($0)") } ?? (meta.email ?? L("新账号"))
                let summary = bridgedKeys > 0
                    ? L("已保存 %@ 并同步本地项目分组", label)
                    : L("已保存 %@ 的登录状态", label)
                await finishAndRefresh(
                    activeAccountId: meta.accountId,
                    summary: summary,
                    detail: L("登录状态已安全保存，以后可直接一键换号，两个账号都会后台实时刷新额度。"),
                    backup: backupPath,
                    onCompleted: onCompleted
                )
            }
        }
    }

    func cancelCapture(onCompleted: @escaping () -> Void = {}) {
        guard case .awaitingLogin(_, _, _, let previousId, _, let backupPath, _) = phase else { return }
        let mode = RunMode.restoreAfterCancel
        Task {
            phase = .running(mode: mode, step: 0)
            let quit = await quitDesktopGracefully()
            guard quit.ok else {
                phase = .failed(quit.error ?? L("无法退出 ChatGPT / Codex 桌面端，请手动退出后重试。"))
                return
            }

            phase = .running(mode: mode, step: 1)
            let err = await Self.restorePreviousAccount(previousAccountId: previousId, backupPath: backupPath)
            phase = .running(mode: mode, step: 2)
            await Self.reopenDesktop(wasRunning: quit.wasRunning, bundlePath: quit.bundlePath ?? Self.detectDesktopAppBundlePath())
            await reloadLocalState()
            if let err {
                phase = .failed(err)
            } else {
                phase = .idle
                onCompleted()
            }
        }
    }

    /// 备选录入入口：打开终端执行 `codex login`，完成后同样回到界面点「已登录，保存并完成」。
    func openTerminalLoginForCapture() {
        guard let codex = WakeProcessRunner.locateCodex() else {
            phase = .failed(L("没有找到 codex 命令行程序，请先在打开的 ChatGPT 桌面端完成登录。"))
            return
        }
        let quotedDir = ShellEscaping.singleQuoted((codex as NSString).deletingLastPathComponent)
        let quotedCodex = ShellEscaping.singleQuoted(codex)
        let script = """
        #!/bin/zsh
        clear
        echo "TokenGlass · Codex 新账号登录"
        echo "浏览器完成授权并看到登录成功后，关闭此窗口，回到 TokenGlass 点「已登录，保存并完成」。"
        echo
        export PATH=\(quotedDir):/usr/local/bin:/opt/homebrew/bin:$PATH
        \(quotedCodex) login
        status=$?
        echo
        if [ $status -eq 0 ]; then
          echo "登录已完成！现在可以回到 TokenGlass 保存。"
        else
          echo "登录未完成（退出码 $status）。"
        fi
        """
        WakeRuntimeSupport.openLoginCommand(named: "login-codex-capture.command", in: TokeiPaths.autoWakeRoot(), script: script)
    }

    func removeAccount(accountId: String, onCompleted: @escaping () -> Void = {}) {
        guard !isBusy else {
            phase = .failed(L("正在执行换号或登录流程，请完成后再移除账号。"))
            return
        }
        guard let norm = CodexAuthSwitcher.normalizedId(accountId) else { return }
        if norm == activeAccountId?.lowercased() {
            phase = .failed(L("不能移除当前正在登录的账号，请先切换到另一个账号。"))
            return
        }
        phase = .running(mode: .prepareCapture(targetNumber: nil), step: 0)
        Task {
            let err = await Self.removeAccountWork(accountId: norm)
            await reloadLocalState()
            if let err {
                phase = .failed(err)
            } else {
                phase = .idle
                WakeOrchestrator.shared.notifyCodexAccountChanged()
                onCompleted()
            }
        }
    }

    func reset() { phase = .idle; refresh() }

    func openBackupFolder(_ path: String?) {
        let fallback = TokeiPaths.codexSwitchBackupsDir().path
        let url = URL(fileURLWithPath: path ?? fallback)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - 内部流程辅助

    private func reloadLocalState() async {
        let snap = await Self.inspectLocalState()
        savedSlices = snap.slices
        activeAccountId = snap.activeAccountId
        localSessionCount = snap.sessionCount
        standaloneCLICheckFailed = (snap.standaloneCLI == nil)
        standaloneCLICount = snap.standaloneCLI ?? 0
    }

    private func finishAndRefresh(
        activeAccountId: String,
        summary: String,
        detail: String,
        backup: String?,
        onCompleted: @escaping () -> Void
    ) async {
        CodexAccounts.recordActiveSwitch(accountId: activeAccountId)
        Self.clearActiveQuotaCache()
        await reloadLocalState()
        phase = .done(summary: summary, detail: detail, backup: backup)
        WakeOrchestrator.shared.notifyCodexAccountChanged()
        onCompleted()
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            onCompleted()
            await reloadLocalState()
        }
    }

    private struct QuitResult: Sendable {
        var ok: Bool
        var wasRunning: Bool
        var bundlePath: String?
        var error: String?
    }

    private func quitDesktopGracefully() async -> QuitResult {
        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: Self.desktopBundleID)
        let bundlePath = runningApps.first?.bundleURL?.path ?? Self.detectDesktopAppBundlePath()
        let wasRunning = !runningApps.isEmpty || Self.codexDesktopProcessesRunning()
        guard wasRunning else {
            return QuitResult(ok: true, wasRunning: false, bundlePath: bundlePath, error: nil)
        }

        for app in runningApps {
            _ = app.terminate()
        }
        if !runningApps.isEmpty {
            _ = await Self.run("/usr/bin/osascript", ["-e", "tell application id \"\(Self.desktopBundleID)\" to quit"])
        }

        var waitedHalfSeconds = 0
        while Self.codexDesktopProcessesRunning() && waitedHalfSeconds < 60 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled {
                return QuitResult(ok: false, wasRunning: true, bundlePath: bundlePath, error: L("已取消操作"))
            }
            waitedHalfSeconds += 1
        }
        if Self.codexDesktopProcessesRunning() {
            return QuitResult(
                ok: false,
                wasRunning: true,
                bundlePath: bundlePath,
                error: L("ChatGPT / Codex 桌面端 30 秒内没有退出，已停止；没有改动任何文件。请手动退出后重试。")
            )
        }
        // 给 SQLite WAL 与 auth.json 留 1.5 秒落盘缓冲
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        return QuitResult(ok: true, wasRunning: true, bundlePath: bundlePath, error: nil)
    }

    // MARK: - 后台工作函数（nonisolated）

    private struct LocalState: Sendable {
        var slices: [String: CodexAuthSliceMeta]
        var activeAccountId: String?
        var sessionCount: Int?
        var standaloneCLI: Int?
    }

    private struct BackupInfo: Sendable {
        var backupURL: URL
        var ownerHash: String?
    }

    private enum BackupResult: Sendable {
        case success(BackupInfo)
        case failure(String)
    }

    private enum SwapResult: Sendable {
        case alreadyTarget
        case switched(bridgedKeys: Int)
        case failed(String)
    }

    private struct CapturePrepInfo: Sendable {
        var backupURL: URL
        var savedAccountId: String?
        var previousOwnerHash: String?
    }

    private enum CapturePrepResult: Sendable {
        case success(CapturePrepInfo)
        case failure(String)
    }

    private enum CaptureSaveResult: Sendable {
        case saved(CodexAuthSliceMeta, bridgedKeys: Int)
        case notReady(String)
        case failed(String)
    }

    nonisolated private static func inspectLocalState() async -> LocalState {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: LocalState(
                    slices: CodexAuthSwitcher.listSlices(),
                    activeAccountId: CodexAuthSwitcher.inspectCurrentAuth()?.accountId,
                    sessionCount: readLocalSessionCount(),
                    standaloneCLI: runningStandaloneCLICount()
                ))
            }
        }
    }

    nonisolated private static func checkStandaloneCLI() async -> Int? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: runningStandaloneCLICount())
            }
        }
    }

    nonisolated private static func backupAndSaveActive() async -> BackupResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try CodexAuthSwitcher.withAuthLock { () -> BackupInfo in
                        let owner = CodexDesktopStateBridge.readRendererOwnerHash()
                        let bk = try CodexAuthSwitcher.backup()
                        if CodexAuthSwitcher.inspectCurrentAuth() != nil {
                            let meta = try CodexAuthSwitcher.saveCurrent(rendererOwnerHash: owner)
                            if let owner {
                                CodexAccounts.mutate { registry in
                                    CodexAccounts.ensureEntry(accountId: meta.accountId, email: meta.email, plan: meta.plan, rendererOwnerHash: owner, in: &registry)
                                }
                            }
                        }
                        return BackupInfo(backupURL: bk, ownerHash: owner)
                    }
                    cont.resume(returning: .success(result))
                } catch let e as CodexSwitchError {
                    cont.resume(returning: .failure(e.localizedDescriptionZh))
                } catch {
                    cont.resume(returning: .failure(error.localizedDescription))
                }
            }
        }
    }

    nonisolated private static func performHotSwap(
        targetAccountId: String,
        fromOwner: String?,
        backupURL: URL
    ) async -> SwapResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let outcome = try CodexAuthSwitcher.withAuthLock { () -> SwapResult in
                        let current = CodexAuthSwitcher.inspectCurrentAuth()?.accountId
                        if current == targetAccountId {
                            return .alreadyTarget
                        }
                        let targetMeta = CodexAuthSwitcher.listSlices()[targetAccountId]
                        let targetOwner = targetMeta?.rendererOwnerHash
                            ?? CodexAccounts.load().accounts[targetAccountId]?.rendererOwnerHash

                        do {
                            try CodexAuthSwitcher.restore(accountId: targetAccountId)

                            var bridgedKeys = 0
                            if let fromOwner, let targetOwner, fromOwner != targetOwner {
                                if case .bridged(let count) = try CodexDesktopStateBridge.bridgeLocalState(
                                    fromOwner: fromOwner,
                                    toOwner: targetOwner,
                                    backupDir: backupURL
                                ) {
                                    bridgedKeys = count
                                }
                            }
                            return .switched(bridgedKeys: bridgedKeys)
                        } catch {
                            var rollbackErrors: [String] = []
                            do {
                                try CodexDesktopStateBridge.rollbackLocalState(backupDir: backupURL)
                            } catch let rbErr {
                                rollbackErrors.append(L("界面状态回滚失败：%@", rbErr.localizedDescription))
                            }
                            do {
                                try CodexAuthSwitcher.rollback(from: backupURL)
                            } catch let rbErr {
                                rollbackErrors.append(L("登录文件回滚失败：%@", rbErr.localizedDescription))
                            }
                            let baseMsg = (error as? CodexSwitchError)?.localizedDescriptionZh ?? error.localizedDescription
                            if rollbackErrors.isEmpty {
                                return .failed(baseMsg + L("（已自动恢复原登录状态）"))
                            } else {
                                return .failed(baseMsg + L("（自动回滚未完全成功：%@，请从备份目录手动恢复：%@）", rollbackErrors.joined(separator: "；"), backupURL.path))
                            }
                        }
                    }
                    cont.resume(returning: outcome)
                } catch let e as CodexSwitchError {
                    cont.resume(returning: .failed(e.localizedDescriptionZh))
                } catch {
                    cont.resume(returning: .failed(error.localizedDescription))
                }
            }
        }
    }

    nonisolated private static func prepareLocalCapture() async -> CapturePrepResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let info = try CodexAuthSwitcher.withAuthLock { () -> CapturePrepInfo in
                        let owner = CodexDesktopStateBridge.readRendererOwnerHash()
                        let prep = try CodexAuthSwitcher.prepareCapture(rendererOwnerHash: owner)
                        return CapturePrepInfo(
                            backupURL: prep.backupURL,
                            savedAccountId: prep.savedAccountId,
                            previousOwnerHash: owner
                        )
                    }
                    cont.resume(returning: .success(info))
                } catch let e as CodexSwitchError {
                    cont.resume(returning: .failure(e.localizedDescriptionZh))
                } catch {
                    cont.resume(returning: .failure(error.localizedDescription))
                }
            }
        }
    }

    nonisolated private static func captureSignedInAccount(
        targetNumber: Int?,
        targetAccountId: String?,
        targetEmail: String?,
        previousAccountId: String?,
        previousOwnerHash: String?,
        backupPath: String?
    ) async -> CaptureSaveResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let current = CodexAuthSwitcher.inspectCurrentAuth() else {
                    cont.resume(returning: .notReady(L("还没检测到新账号登录，请在 ChatGPT 桌面端或终端完成登录后再点保存。")))
                    return
                }
                let prevNorm = CodexAuthSwitcher.normalizedId(previousAccountId)
                let targetNorm = CodexAuthSwitcher.normalizedId(targetAccountId)
                if let prev = prevNorm, current.accountId == prev, targetNorm != prev {
                    if let num = targetNumber {
                        let label = targetEmail.flatMap { $0.isEmpty ? nil : L("账号 %@（%@）", "\(num)", $0) } ?? L("账号 %@", "\(num)")
                        cont.resume(returning: .notReady(L("当前登录的还是原账号，请确认已登录 %@ 后再点保存。", label)))
                    } else {
                        cont.resume(returning: .notReady(L("当前登录的还是原账号，请确认已切换到新账号后再点保存。")))
                    }
                    return
                }
                do {
                    let result = try CodexAuthSwitcher.withAuthLock { () -> (CodexAuthSliceMeta, Int) in
                        let toOwner = CodexDesktopStateBridge.readRendererOwnerHash()
                        let meta = try CodexAuthSwitcher.saveCurrent(rendererOwnerHash: toOwner)
                        var bridged = 0
                        if let fromOwner = previousOwnerHash, let toOwner, fromOwner != toOwner, let backupPath {
                            let bkURL = URL(fileURLWithPath: backupPath)
                            if let outcome = try? CodexDesktopStateBridge.bridgeLocalState(
                                fromOwner: fromOwner,
                                toOwner: toOwner,
                                backupDir: bkURL
                            ), case .bridged(let count) = outcome {
                                bridged = count
                            }
                        }
                        CodexAccounts.mutate { registry in
                            var changed = CodexAccounts.ensureEntry(
                                accountId: meta.accountId,
                                email: meta.email,
                                plan: meta.plan,
                                rendererOwnerHash: meta.rendererOwnerHash,
                                in: &registry
                            )
                            if CodexAccounts.recordActiveSwitch(accountId: meta.accountId, at: Int(Date().timeIntervalSince1970), in: &registry) {
                                changed = true
                            }
                            return changed
                        }
                        return (meta, bridged)
                    }
                    cont.resume(returning: .saved(result.0, bridgedKeys: result.1))
                } catch let e as CodexSwitchError {
                    cont.resume(returning: .failed(e.localizedDescriptionZh))
                } catch {
                    cont.resume(returning: .failed(error.localizedDescription))
                }
            }
        }
    }

    nonisolated private static func restorePreviousAccount(previousAccountId: String?, backupPath: String?) async -> String? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try CodexAuthSwitcher.withAuthLock {
                        if let previousAccountId {
                            try CodexAuthSwitcher.restore(accountId: previousAccountId)
                            return
                        }
                        if let backupPath {
                            try CodexAuthSwitcher.rollback(from: URL(fileURLWithPath: backupPath))
                        }
                    }
                    cont.resume(returning: nil)
                } catch let e as CodexSwitchError {
                    cont.resume(returning: e.localizedDescriptionZh)
                } catch {
                    cont.resume(returning: error.localizedDescription)
                }
            }
        }
    }

    nonisolated private static func removeAccountWork(accountId: String) async -> String? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let refusal = try CodexAuthSwitcher.withAuthLock { () -> String? in
                        if let currentId = CodexAuthSwitcher.inspectCurrentAuth()?.accountId,
                           currentId == accountId {
                            return L("不能移除当前正在登录的账号，请先切换到另一个账号。")
                        }
                        try CodexAuthSwitcher.removeSlice(accountId: accountId)
                        return nil
                    }
                    if let refusal {
                        cont.resume(returning: refusal)
                        return
                    }
                    CodexAccounts.mutate { registry in
                        CodexAccounts.removeAccount(accountId, in: &registry)
                    }
                    cont.resume(returning: nil)
                } catch let e as CodexSwitchError {
                    cont.resume(returning: e.localizedDescriptionZh)
                } catch {
                    cont.resume(returning: error.localizedDescription)
                }
            }
        }
    }

    // MARK: - 进程与本机信息辅助（不读环境变量、不触碰密钥）

    nonisolated private static func clearActiveQuotaCache() {
        let cache = TokeiPaths.tokeiDir().appendingPathComponent("codex_quota_cache.json")
        try? FileManager.default.removeItem(at: cache)
    }

    nonisolated static func detectDesktopAppBundlePath() -> String? {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: desktopBundleID).first,
           let path = app.bundleURL?.path, !path.isEmpty {
            return path
        }
        let candidates = ["/Applications/ChatGPT.app", "/Applications/Codex.app"]
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    nonisolated private static func reopenDesktop(wasRunning: Bool, bundlePath: String?) async {
        guard wasRunning, let bundlePath else { return }
        _ = await run("/usr/bin/open", ["-a", bundlePath])
    }

    nonisolated static func codexDesktopProcessesRunning() -> Bool {
        if !NSRunningApplication.runningApplications(withBundleIdentifier: desktopBundleID).isEmpty {
            return true
        }
        let r = SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axo", "command"],
            timeout: 5,
            mergeStderr: false
        )
        guard r.succeeded else { return true }
        for line in r.stdoutText.split(separator: "\n") {
            let cmd = line.trimmingCharacters(in: .whitespaces)
            if cmd == "/Applications/ChatGPT.app/Contents/MacOS/ChatGPT"
                || cmd == "/Applications/Codex.app/Contents/MacOS/Codex"
                || cmd.contains("/ChatGPT.app/Contents/Resources/codex-cli/")
                || cmd.contains("/Codex.app/Contents/Resources/codex-cli/")
                || cmd.contains("/Codex Framework.framework/") {
                return true
            }
        }
        return false
    }

    /// 统计独立于 ChatGPT/Codex 桌面端和 TokenGlass 自身之外正在运行的终端 `codex` 进程数；无法检查时返回 nil（fail-closed）。
    nonisolated static func runningStandaloneCLICount() -> Int? {
        let r = SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axo", "pid,ppid,command"],
            timeout: 5,
            mergeStderr: false
        )
        guard r.succeeded else { return nil }

        struct ProcInfo {
            var pid: Int32
            var ppid: Int32
            var command: String
        }
        var procs: [ProcInfo] = []
        var children: [Int32: [Int32]] = [:]
        var desktopRoots: Set<Int32> = Set(
            NSRunningApplication.runningApplications(withBundleIdentifier: desktopBundleID).map(\.processIdentifier)
        )
        let myPID = getpid()

        for line in r.stdoutText.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let firstSpace = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }) else { continue }
            let pidPart = String(trimmed[..<firstSpace])
            let rest1 = trimmed[firstSpace...].trimmingCharacters(in: .whitespaces)
            guard let secondSpace = rest1.firstIndex(where: { $0 == " " || $0 == "\t" }) else { continue }
            let ppidPart = String(rest1[..<secondSpace])
            let cmd = rest1[secondSpace...].trimmingCharacters(in: .whitespaces)
            guard let pid = Int32(pidPart), let ppid = Int32(ppidPart) else { continue }
            procs.append(ProcInfo(pid: pid, ppid: ppid, command: cmd))
            children[ppid, default: []].append(pid)
            if cmd == "/Applications/ChatGPT.app/Contents/MacOS/ChatGPT"
                || cmd == "/Applications/Codex.app/Contents/MacOS/Codex" {
                desktopRoots.insert(pid)
            }
        }

        // BFS 排除桌面端与 TokenGlass 自身进程树
        var excluded: Set<Int32> = [myPID]
        var queue = Array(desktopRoots) + [myPID]
        excluded.formUnion(desktopRoots)
        while let current = queue.popLast() {
            for child in children[current] ?? [] where excluded.insert(child).inserted {
                queue.append(child)
            }
        }

        var count = 0
        for p in procs where !excluded.contains(p.pid) {
            if p.command.contains("/ChatGPT.app/") || p.command.contains("/Codex.app/") { continue }
            let tokens = p.command.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            let firstToken = tokens.first ?? ""
            let base = (firstToken as NSString).lastPathComponent
            if base == "codex" {
                let args = Array(tokens.dropFirst())
                // 跳过单纯查看状态或版本的瞬间命令（按精确参数位置匹配）
                if args == ["--version"] || args == ["-V"] || args == ["login", "status"] { continue }
                count += 1
            }
        }
        return count
    }

    nonisolated private static func readLocalSessionCount() -> Int? {
        let dbURL = TokeiPaths.codexHomeDir().appendingPathComponent("state_5.sqlite")
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM threads", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int(stmt, 0))
    }

    nonisolated private static func run(_ exe: String, _ args: [String]) async -> (ok: Bool, text: String) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = SubprocessRunner.run(
                    executableURL: URL(fileURLWithPath: exe),
                    arguments: args,
                    timeout: 60,
                    mergeStderr: true
                )
                if let err = result.launchError {
                    cont.resume(returning: (false, err))
                    return
                }
                cont.resume(returning: (result.succeeded, result.stdoutText))
            }
        }
    }
}

// MARK: - Codex 卡里的「换号与同步」界面（对齐 ClaudeSessionSyncSection 与已确认效果图）

struct CodexSessionSyncSection: View {
    @ObservedObject var sync: CodexAccountSync
    var target: CodexSwitchTarget?
    var pickedAccount: CodexAccountReport? = nil
    var isSingleAccount: Bool = false
    var hasExpiredAccount: Bool = false
    var showsHeader: Bool = false
    /// 外部要求直接弹「重新登录」确认（如点击异常诊断条「去重新登录」）
    var reloginRequestToken: Int = 0
    var onReloginRequestHandled: () -> Void = {}
    var onCompleted: () -> Void = {}

    private enum ConfirmAction: Equatable {
        case switchAccount
        case relogin
        case addAccount
    }

    @State private var confirmAction: ConfirmAction?
    @State private var showWhy = false
    @State private var copiedEmail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsHeader {
                HStack {
                    Label(L("换号与同步"), systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: Theme.fontSize(12.5), weight: .semibold))
                    Spacer(minLength: 4)
                    CodexSessionSyncChip(sync: sync, hasTargetSlice: target.map { sync.hasSlice(forAccountId: $0.accountId) } ?? false, hasExpired: hasExpiredAccount)
                }
            }
            switch sync.phase {
            case .idle:
                idleBody
            case .running(let mode, let step):
                runningBody(mode: mode, step: step)
            case .awaitingLogin(let targetNumber, _, let targetEmail, let previousId, _, _, let notice):
                awaitingLoginBody(
                    targetNumber: targetNumber,
                    targetEmail: targetEmail,
                    hasPreviousAccount: previousId != nil,
                    notice: notice
                )
            case .blocked(let msg):
                blockedBody(msg)
            case .done(let summary, let detail, let backup):
                doneBody(summary: summary, detail: detail, backup: backup)
            case .failed(let msg):
                failedBody(msg)
            }
        }
        .onAppear {
            if reloginRequestToken > 0 {
                confirmAction = .relogin
                onReloginRequestHandled()
            }
        }
        .onChange(of: reloginRequestToken) { token in
            guard token > 0 else { return }
            withAnimation(Motion.expand) { confirmAction = .relogin }
            onReloginRequestHandled()
        }
    }

    @ViewBuilder
    private var idleBody: some View {
        if let action = confirmAction {
            confirmBox(for: action)
        } else if isSingleAccount {
            primaryButton(L("首次登录第二个账号"), solid: true) {
                withAnimation(Motion.expand) { confirmAction = .addAccount }
            }
            Text(L("不会退出当前账号（保留服务端登录），保存第二个账号后即可像 Claude 一样一键换号，两个账号同时后台刷新实时额度。"))
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.tTertiary)
                .fixedSize(horizontal: false, vertical: true)
        } else if let target {
            let hasSlice = sync.hasSlice(forAccountId: target.accountId)
            if let count = sync.localSessionCount, count > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.codex)
                    Text(L("本地 %@ 个会话共用 · 侧栏项目自动同步", "\(count)"))
                        .font(.system(size: Theme.fontSize(11)))
                        .foregroundStyle(Theme.tSecondary)
                }
                .padding(.horizontal, 2)
            }
            if hasSlice {
                primaryButton(L("一键换到账号 %@", "\(target.number)"), solid: true) {
                    withAnimation(Motion.expand) { confirmAction = .switchAccount }
                }
            } else {
                primaryButton(L("首次登录账号 %@", "\(target.number)"), solid: true) {
                    withAnimation(Motion.expand) { confirmAction = .addAccount }
                }
            }
            HStack(spacing: 8) {
                smallButton(L("重新登录"), solid: false) {
                    withAnimation(Motion.expand) { confirmAction = .relogin }
                }
                if let email = target.email, !email.isEmpty {
                    Text(L("目标：%@", email))
                        .font(.system(size: Theme.fontSize(10)))
                        .foregroundStyle(Theme.tTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            whyDisclosure
        }
    }

    private var whyDisclosure: some View {
        let why = VStack(alignment: .leading, spacing: 3) {
            Text(L("① 本机历史会话 100% 保留：两个账号共用同一会话目录，切号无需复制文件。"))
            Text(L("② 工作区与项目分组自动桥接：退出桌面端后同步本地目录、置顶与排序，云端项目各自隔离。"))
            Text(L("③ 云端普通 ChatGPT 聊天按账号服务端隔离，不会跨号搬运。"))
        }
        .font(.system(size: Theme.fontSize(10.5)))
        .foregroundStyle(Theme.tTertiary)
        .fixedSize(horizontal: false, vertical: true)

        return VStack(alignment: .leading, spacing: 0) {
            Button { Disclosure.toggle($showWhy) } label: {
                HStack(spacing: 4) {
                    Label(showWhy ? L("收起说明") : L("换号时会发生什么"), systemImage: "info.circle")
                    DisclosureChevron(open: showWhy, size: 8)
                }
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.tTertiary)
            }
            .buttonStyle(.plain)
            DisclosureReveal(open: showWhy) { why.padding(.top, 8) }
        }
    }

    private func confirmBox(for action: ConfirmAction) -> some View {
        let targetNum = target?.number ?? 2
        let reloginEmail = pickedAccount?.accountEmail ?? target?.email
        let reloginNum = pickedAccount?.accountBadge ?? target?.number
        let (heading, desc, btnTitle): (String, String, String) = {
            switch action {
            case .switchAccount:
                return (
                    L("现在退出 ChatGPT / Codex 桌面端并一键切换到账号 %@？", "\(targetNum)"),
                    L("正在运行的会话会中断。会自动备份令牌、回存当前号最新登录态、桥接侧边栏项目并按原路径重开桌面端。"),
                    L("立即切换")
                )
            case .addAccount:
                return (
                    L("首次登录新账号？"),
                    L("会先保存当前账号的登录状态（不会退出服务端），再打开登录页让你授权新账号；登完回到这里点保存即可。"),
                    L("去登录")
                )
            case .relogin:
                let title = reloginNum.map { L("重新登录账号 %@？", "\($0)") } ?? L("重新登录账号？")
                return (
                    title,
                    L("会先保存当前账号的登录状态（不会退出服务端），再打开登录页让你重新授权；登完回到这里点保存即可。"),
                    L("去登录")
                )
            }
        }()

        return VStack(alignment: .leading, spacing: 8) {
            Text(heading)
                .font(.system(size: Theme.fontSize(12), weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            if action == .relogin, let email = reloginEmail, !email.isEmpty {
                emailCopyRow(email)
            }
            Text(desc)
                .font(.system(size: Theme.fontSize(11)))
                .foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                smallButton(btnTitle, solid: true) {
                    withAnimation(Motion.expand) { confirmAction = nil }
                    switch action {
                    case .switchAccount:
                        if let target { sync.startSwitch(to: target, onCompleted: onCompleted) }
                    case .addAccount:
                        sync.startPrepareCapture(for: nil)
                    case .relogin:
                        let reloginTarget = pickedAccount.map {
                            CodexSwitchTarget(number: $0.accountBadge, accountId: $0.accountId, email: $0.accountEmail)
                        } ?? target
                        sync.startPrepareCapture(for: reloginTarget)
                    }
                }
                smallButton(L("取消"), solid: false) {
                    withAnimation(Motion.expand) { confirmAction = nil }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.controlFill))
    }

    private func runningBody(mode: CodexAccountSync.RunMode, step: Int) -> some View {
        let steps: [String] = {
            switch mode {
            case .switchAccount(let num):
                return [
                    L("退出 ChatGPT 桌面端并等待后台服务落盘"),
                    L("备份并保存当前账号最新登录令牌"),
                    L("写入账号 %@ 登录态并桥接侧边栏与项目分组", "\(num)"),
                    L("重新打开 ChatGPT 桌面端"),
                ]
            case .prepareCapture:
                return [
                    L("退出 ChatGPT 桌面端"),
                    L("备份并保护当前账号登录状态"),
                    L("打开登录页等待登录"),
                ]
            case .finishCapture(let num):
                let label = num.map { L("账号 %@", "\($0)") } ?? L("新账号")
                return [
                    L("退出 ChatGPT 桌面端"),
                    L("保存 %@ 登录状态并同步项目分组", label),
                    L("重新打开 ChatGPT 桌面端"),
                ]
            case .restoreAfterCancel:
                return [
                    L("退出 ChatGPT 桌面端"),
                    L("恢复原账号登录状态"),
                    L("重新打开 ChatGPT 桌面端"),
                ]
            }
        }()

        return VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(steps.enumerated()), id: \.offset) { idx, title in
                stepRow(title, state: step > idx ? 2 : (step == idx ? 1 : 0))
            }
        }
    }

    private func awaitingLoginBody(
        targetNumber: Int?,
        targetEmail: String?,
        hasPreviousAccount: Bool,
        notice: String?
    ) -> some View {
        let title = targetNumber.map { L("等待登录账号 %@", "\($0)") } ?? L("等待登录新账号")
        return VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: Theme.fontSize(12), weight: .semibold))
            if let email = targetEmail, !email.isEmpty {
                emailCopyRow(email)
            }
            Text(hasPreviousAccount
                 ? L("原账号登录状态已安全保留（未退出服务端）。请在 ChatGPT 桌面端或终端完成新账号登录，看到主界面后点下方保存：")
                 : L("请在 ChatGPT 桌面端或终端完成新账号登录，看到主界面后点下方保存："))
                .font(.system(size: Theme.fontSize(11)))
                .foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let notice {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.warnOrange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            primaryButton(L("已登录，保存并完成"), solid: true) {
                sync.finishCapture(onCompleted: onCompleted)
            }
            HStack(spacing: 8) {
                smallButton(hasPreviousAccount ? L("取消并恢复原账号") : L("取消"), solid: false) {
                    sync.cancelCapture(onCompleted: onCompleted)
                }
                smallButton(L("改用终端 codex login 录入"), solid: false) {
                    sync.openTerminalLoginForCapture()
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.controlFill))
    }

    private func blockedBody(_ msg: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: Theme.fontSize(11)))
                    .foregroundStyle(Theme.warnOrange)
                Text(msg)
                    .font(.system(size: Theme.fontSize(10.5)))
                    .foregroundStyle(Theme.warnOrange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.warnOrange.opacity(0.11)))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Theme.warnOrange.opacity(0.28), lineWidth: 0.5))

            smallButton(L("重新检测"), solid: true) {
                sync.recheckCLIAndReset()
            }
        }
    }

    private func doneBody(summary: String, detail: String, backup: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            stepRow(summary, state: 2)
            Text(detail)
                .font(.system(size: Theme.fontSize(11)))
                .foregroundStyle(Theme.tSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if backup != nil {
                    smallButton(L("打开备份文件夹"), solid: false) { sync.openBackupFolder(backup) }
                }
                smallButton(L("完成"), solid: false) { sync.reset() }
            }
        }
    }

    private func failedBody(_ msg: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(msg, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: Theme.fontSize(11.5)))
                .foregroundStyle(Theme.warnOrange)
                .fixedSize(horizontal: false, vertical: true)
            smallButton(L("返回"), solid: false) { sync.reset() }
        }
    }

    private func emailCopyRow(_ email: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "envelope.fill")
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.accent)
            Text(email)
                .font(.num(Theme.fontSize(11), .semibold))
                .foregroundStyle(Theme.tPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(email, forType: .string)
                copiedEmail = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedEmail = false }
            } label: {
                Text(copiedEmail ? L("已复制") : L("复制邮箱"))
                    .font(.system(size: Theme.fontSize(10.5), weight: .medium))
                    .foregroundStyle(copiedEmail ? Theme.okGreen : Theme.accent)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill((copiedEmail ? Theme.okGreen : Theme.accent).opacity(0.14)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.cardFill))
    }

    private func stepRow(_ title: String, state: Int) -> some View {
        HStack(spacing: 8) {
            switch state {
            case 2: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.okGreen)
            case 1: ProgressView().controlSize(.mini)
            default: Image(systemName: "circle").foregroundStyle(Theme.tTertiary)
            }
            Text(title)
                .font(.system(size: Theme.fontSize(12)))
                .foregroundStyle(state == 0 ? Theme.tTertiary : Theme.tPrimary)
        }
    }

    private func primaryButton(_ title: String, solid: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: Theme.fontSize(12.5), weight: .semibold))
                .foregroundStyle(solid ? Theme.onAccent : Theme.accent)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(solid ? Theme.accent : Theme.accent.opacity(0.14)))
        }
        .buttonStyle(.plain)
    }

    private func smallButton(_ title: String, solid: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: Theme.fontSize(11), weight: .medium))
                .foregroundStyle(solid ? Theme.onAccent : Theme.tPrimary)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Capsule().fill(solid ? Theme.accent : Theme.controlFill))
        }
        .buttonStyle(.plain)
    }
}

struct CodexSessionSyncChip: View {
    @ObservedObject var sync: CodexAccountSync
    var hasTargetSlice: Bool = true
    var hasExpired: Bool = false

    var body: some View {
        switch sync.phase {
        case .running(let mode, _):
            switch mode {
            case .switchAccount: AccountChip(text: L("切号中"), color: Theme.warnOrange)
            case .prepareCapture: AccountChip(text: L("准备登录"), color: Theme.warnOrange)
            case .finishCapture: AccountChip(text: L("保存中"), color: Theme.warnOrange)
            case .restoreAfterCancel: AccountChip(text: L("恢复中"), color: Theme.warnOrange)
            }
        case .awaitingLogin:
            AccountChip(text: L("等待登录"), color: Theme.warnOrange)
        case .blocked:
            AccountChip(text: L("检测到阻塞"), color: Theme.warnOrange)
        case .done:
            AccountChip(text: L("已完成"), color: Theme.okGreen)
        case .failed:
            AccountChip(text: L("失败"), color: Theme.warnOrange)
        case .idle:
            if hasExpired {
                AccountChip(text: L("需重新登录"), color: Theme.warnOrange)
            } else if !hasTargetSlice {
                AccountChip(text: L("待首次登录"), color: Theme.warnOrange)
            } else {
                AccountChip(text: L("可一键换号"), color: Theme.okGreen)
            }
        }
    }
}
