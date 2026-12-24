import CryptoKit
import Foundation
import TokeiUpdateSecurity

/// Codex CLI 适配器：实现通用 `WakeProvider` 协议，支持多账号独立自动唤醒。
/// - 单账号（< 2 个注册账号）：保持 `.codexDefault` 100% 兼容原有行为；
/// - 多账号（>= 2 个注册账号）：按编号动态发现 `.codex(accountId:)`，各号独立状态、独立开关、独立唤醒；
/// - 未登录账号隔离执行：在 `codex-wake-tmp/<id>-<uuid>` 私密临时 `CODEX_HOME`（`0700`/`0600`）运行 `codex`，
///   绝不触碰当前活跃 `~/.codex/auth.json`；若期间发生 `refresh_token` 轮换，则在跨进程锁内校验后原子回写切片仓，
///   退出后立即销毁临时目录；
/// - 唤醒参数维持 `--ephemeral` + `--ignore-user-config` + `-s read-only`，不写会话日志、不进用量统计。
final class CodexWakeProvider: WakeProvider {
    let toolId = "codex"
    let displayName = "Codex"
    let supportsBackgroundQuota = false
    let missingBinaryMessage = L("没有找到 codex 命令行程序，请先安装 Codex CLI。")

    static let wakeArguments = [
        "exec", "--ephemeral", "--ignore-user-config", "--skip-git-repo-check",
        "-s", "read-only", "--json", "Reply with the single word: ok",
    ]
    static let loginStatusArguments = ["login", "status"]
    static let blockedEnvironment: Set<String> = ["OPENAI_API_KEY", "OPENAI_BASE_URL", "CODEX_API_KEY", "CODEX_HOME"]

    typealias CommandRunner = (
        _ executable: String,
        _ arguments: [String],
        _ environment: [String: String],
        _ workingDirectory: URL,
        _ timeout: TimeInterval
    ) -> WakeProcessRunner.Output?

    struct AccountEntrySnapshot: Equatable, Sendable {
        var accountId: String
        var number: Int
        var email: String?
    }

    private let root: URL
    private let workDirectory: URL
    private let wakeTempRoot: URL
    private let codexHomeURL: URL
    private let vaultDirURL: URL
    private let lockFileURL: URL
    private let stateDirURL: URL
    private let accountsProvider: () -> [AccountEntrySnapshot]
    private let activityChecker: (Int) -> Bool
    private let commandRunner: CommandRunner
    private let quotaLock = NSLock()
    private var latestQuotaByTarget: [WakeTargetID: WakeExternalQuota] = [:]

    init(
        root: URL = TokeiPaths.autoWakeRoot(),
        codexHomeURL: URL = TokeiPaths.codexHomeDir(),
        vaultDirURL: URL = TokeiPaths.codexSwitchVaultDir(),
        lockFileURL: URL = TokeiPaths.codexAuthMutationLockFile(),
        stateDirURL: URL = TokeiPaths.tokeiDir(),
        accountsProvider: (() -> [AccountEntrySnapshot])? = nil,
        activityChecker: ((Int) -> Bool)? = nil,
        commandRunner: CommandRunner? = nil
    ) {
        self.root = root
        self.workDirectory = root.appendingPathComponent("autowake-cwd", isDirectory: true)
        self.wakeTempRoot = root.appendingPathComponent("codex-wake-tmp", isDirectory: true)
        self.codexHomeURL = codexHomeURL
        self.vaultDirURL = vaultDirURL
        self.lockFileURL = lockFileURL
        self.stateDirURL = stateDirURL
        self.accountsProvider = accountsProvider ?? {
            CodexAccounts.load().accounts.map { id, entry in
                AccountEntrySnapshot(accountId: id.lowercased(), number: entry.number, email: entry.email)
            }
        }
        if let activityChecker {
            self.activityChecker = activityChecker
        } else {
            let probe = WakeActivityProbe(tool: .codex)
            self.activityChecker = { probe.hasActivity(after: $0) }
        }
        self.commandRunner = commandRunner ?? { exe, args, env, cwd, timeout in
            WakeProcessRunner.run(
                executable: exe,
                arguments: args,
                environment: env,
                workingDirectory: cwd,
                timeout: timeout
            )
        }
        Self.cleanupStaleTempDirs(in: wakeTempRoot)
    }

    static var codexHome: String {
        TokeiPaths.codexHomeDir().path
    }

    static func cachePrefix(forAccountId accountId: String) -> String {
        let digest = SHA256.hash(data: Data(accountId.lowercased().utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(12).description
    }

    // MARK: - WakeProvider

    func locateBinary() -> String? {
        WakeProcessRunner.locateCodex()
    }

    func discoverTargets() -> [WakeTargetDescriptor] {
        let accounts = accountsProvider()
        guard accounts.count >= 2 else {
            return [
                WakeTargetDescriptor(
                    id: .codexDefault,
                    displayOrder: 1,
                    configDir: codexHomeURL.path,
                    defaultLabel: "Codex"
                ),
            ]
        }
        let activeId = CodexAuthSwitcher.inspectCurrentAuth(codexHome: codexHomeURL)?.accountId
        let slices = CodexAuthSwitcher.listSlices(vaultDir: vaultDirURL)
        let ordered = accounts.sorted { ($0.number, $0.accountId) < ($1.number, $1.accountId) }
        return ordered.map { acct in
            let id = acct.accountId.lowercased()
            let configDir: String?
            if id == activeId {
                configDir = codexHomeURL.path
            } else if slices[id] != nil {
                configDir = vaultDirURL.appendingPathComponent(id, isDirectory: true).path
            } else {
                configDir = nil
            }
            return WakeTargetDescriptor(
                id: .codex(accountId: id),
                displayOrder: acct.number,
                configDir: configDir,
                defaultLabel: acct.email ?? L("账号 %@", "\(acct.number)")
            )
        }
    }

    func hasLocalLogin(target: WakeTargetDescriptor) -> Bool {
        guard let dir = target.configDir else { return false }
        return FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent("auth.json"))
    }

    func credentialFilePaths(for target: WakeTargetDescriptor) -> [String] {
        guard let dir = target.configDir else { return [] }
        return [(dir as NSString).appendingPathComponent("auth.json")]
    }

    /// 仅监听 `~/.codex` 与每个账号的独立切片子目录，绝不监听 `~/.tokei` 根目录。
    func watchedAuthDirectories() -> [String] {
        let fm = FileManager.default
        var dirs: Set<String> = []
        if fm.fileExists(atPath: codexHomeURL.path) {
            dirs.insert(codexHomeURL.path)
        }
        for target in discoverTargets() {
            if let dir = target.configDir, fm.fileExists(atPath: dir) {
                dirs.insert(dir)
            }
        }
        return dirs.sorted()
    }

    func desktopCovers(target: WakeTargetDescriptor, state: WakeTargetState, now: Int) -> Bool {
        false
    }

    func hasRecentLocalActivity(after epoch: Int) -> Bool {
        activityChecker(epoch)
    }

    /// 未登录账号绝不能把活跃账号的本机聊天误判为自己正在使用。
    func hasRecentLocalActivity(for target: WakeTargetDescriptor, after epoch: Int) -> Bool {
        if let targetId = target.id.codexAccountId {
            let activeId = CodexAuthSwitcher.inspectCurrentAuth(codexHome: codexHomeURL)?.accountId
            guard activeId == targetId else { return false }
        }
        return activityChecker(epoch)
    }

    func knownWeekFullUntil(target: WakeTargetDescriptor, state: WakeTargetState, now: Int) -> Int? {
        quotaLock.lock()
        let q = latestQuotaByTarget[target.id]
        quotaLock.unlock()
        guard let used = q?.weekUsed, used >= 100, let reset = q?.weekReset, reset > now else { return nil }
        return reset
    }

    func probeAuth(target: WakeTargetDescriptor, binary: String) -> WakeAuthProbeResult {
        let hasFile = hasLocalLogin(target: target)
        guard hasFile else { return .unconfigured }
        let run = runWithTargetCodexHome(
            target: target,
            binary: binary,
            arguments: Self.loginStatusArguments,
            timeout: 15
        )
        if run.missingSlice { return .unconfigured }
        return CodexWakeOutput.parseLoginStatus(status: run.output?.status, text: run.output?.text ?? "", hasAuthFile: hasFile)
    }

    func probeQuota(target: WakeTargetDescriptor, binary: String, now: Int) -> WakeQuotaReading? {
        nil
    }

    func executeWake(target: WakeTargetDescriptor, binary: String, now: Int) -> WakeExecutionOutcome {
        let run = runWithTargetCodexHome(
            target: target,
            binary: binary,
            arguments: Self.wakeArguments,
            timeout: WakeProcessRunner.defaultTimeout
        )
        if run.missingSlice {
            return .authExpired(reason: L("尚未保存该账号的登录状态，请重新登录。"))
        }
        quotaLock.lock()
        let weekReset = latestQuotaByTarget[target.id]?.weekReset
        quotaLock.unlock()
        return CodexWakeOutput.parse(status: run.output?.status, text: run.output?.text ?? "", weekReset: weekReset)
    }

    func didExecuteWake(target: WakeTargetDescriptor, outcome: WakeExecutionOutcome, now: Int) {
        guard case .ok = outcome else { return }
        let fm = FileManager.default
        if let acctId = target.id.codexAccountId {
            let activeId = CodexAuthSwitcher.inspectCurrentAuth(codexHome: codexHomeURL)?.accountId
            if acctId == activeId {
                try? fm.removeItem(at: stateDirURL.appendingPathComponent("codex_quota_cache.json"))
            } else {
                let prefix = Self.cachePrefix(forAccountId: acctId)
                try? fm.removeItem(at: stateDirURL.appendingPathComponent("codex_quota_cache_\(prefix).json"))
            }
        } else {
            try? fm.removeItem(at: stateDirURL.appendingPathComponent("codex_quota_cache.json"))
        }
    }

    func resetExternalQuota() {
        quotaLock.lock()
        latestQuotaByTarget.removeAll()
        quotaLock.unlock()
    }

    @discardableResult
    func applyExternalQuota(_ quota: WakeExternalQuota, into state: inout WakeTargetState, now: Int) -> WakeNotificationEvent? {
        applyExternalQuota(quota, for: .codexDefault, isActiveAccount: true, into: &state, now: now)
    }

    @discardableResult
    func applyExternalQuota(
        _ quota: WakeExternalQuota,
        for targetId: WakeTargetID,
        isActiveAccount: Bool,
        into state: inout WakeTargetState,
        now: Int
    ) -> WakeNotificationEvent? {
        quotaLock.lock()
        latestQuotaByTarget[targetId] = quota
        quotaLock.unlock()
        let near = isActiveAccount ? (quota.readAt.map { activityChecker($0 - 300) } ?? false) : false
        return CodexSnapshotTrust.observe(&state, quota: quota, activityNearRead: near, now: now)
    }

    func didObserveReading(
        target: WakeTargetDescriptor,
        state: WakeTargetState,
        reading: WakeQuotaReading,
        now: Int
    ) -> Bool {
        false
    }

    func openLoginTerminal(target: WakeTargetDescriptor, emailHint: String?) {
        guard let codex = locateBinary() else { return }
        let quotedDir = ShellEscaping.singleQuoted((codex as NSString).deletingLastPathComponent)
        let quotedCodex = ShellEscaping.singleQuoted(codex)
        let activeId = CodexAuthSwitcher.inspectCurrentAuth(codexHome: codexHomeURL)?.accountId

        if let targetAcct = target.id.codexAccountId, targetAcct != activeId {
            // 未登录账号：在私密临时 CODEX_HOME 中登录，校验 account_id 匹配后在跨进程锁内原子写入切片仓，绝不碰活跃登录态。
            let sliceDir = vaultDirURL.appendingPathComponent(targetAcct, isDirectory: true).path
            try? AtomicFileStore.ensurePrivateDirectory(vaultDirURL)
            try? AtomicFileStore.ensurePrivateDirectory(URL(fileURLWithPath: sliceDir, isDirectory: true))
            let quotedSliceDir = ShellEscaping.singleQuoted(sliceDir)
            let quotedLockFile = ShellEscaping.singleQuoted(lockFileURL.path)
            let quotedExpected = ShellEscaping.singleQuoted(targetAcct)
            let quotedTempParent = ShellEscaping.singleQuoted(wakeTempRoot.path)
            let emailHintLine: String
            if let email = emailHint?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
                emailHintLine = "printf '目标账号邮箱：%s\\n' " + ShellEscaping.singleQuoted(email)
            } else {
                emailHintLine = "echo '请确认在浏览器中登录的是该编号对应的 ChatGPT 账号'"
            }
            let script = """
            #!/bin/zsh
            set -u
            clear
            echo "TokenGlass · Codex 未登录账号独立重新登录（不影响当前桌面端）"
            \(emailHintLine)
            echo "如浏览器默认是另一个账号，请将授权链接复制到无痕窗口打开完成登录。"
            echo
            mkdir -p \(quotedTempParent) || exit 1
            chmod 700 \(quotedTempParent) 2>/dev/null || true
            TMPHOME="$(mktemp -d \(quotedTempParent)/codex-relogin.XXXXXX)" || exit 1
            [ -n "$TMPHOME" ] && [ -d "$TMPHOME" ] || { echo "无法创建临时登录目录，已停止。"; exit 1; }
            chmod 700 "$TMPHOME" || exit 1
            trap 'rm -rf "$TMPHOME"' EXIT INT TERM HUP
            unset OPENAI_API_KEY OPENAI_BASE_URL CODEX_API_KEY
            export PATH=\(quotedDir):/usr/local/bin:/opt/homebrew/bin:$PATH
            export CODEX_HOME="$TMPHOME"
            \(quotedCodex) login
            status=$?
            echo
            if [ $status -ne 0 ] || [ ! -f "$TMPHOME/auth.json" ]; then
              echo "登录未完成（退出码 $status）。"
              exit 1
            fi
            /usr/bin/python3 -I - "$TMPHOME/auth.json" \(quotedSliceDir) \(quotedLockFile) \(quotedExpected) <<'PY'
            import base64, fcntl, json, os, sys, tempfile
            src, slice_dir, lock_path, expected = sys.argv[1:5]
            expected = expected.strip().lower()
            try:
                raw = open(src, "rb").read()
                data = json.loads(raw)
            except Exception as e:
                print(f"读取新登录文件失败：{e}")
                sys.exit(1)
            tokens = data.get("tokens") if isinstance(data.get("tokens"), dict) else {}
            def jwt_auth(tok):
                if not isinstance(tok, str) or tok.count(".") < 2:
                    return {}
                try:
                    part = tok.split(".")[1]
                    claims = json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))
                    claim = claims.get("https://api.openai.com/auth")
                    return claim if isinstance(claim, dict) else {}
                except Exception:
                    return {}
            acct = tokens.get("account_id") or data.get("account_id")
            if not acct:
                acct = jwt_auth(tokens.get("access_token")).get("chatgpt_account_id") or jwt_auth(tokens.get("id_token")).get("chatgpt_account_id")
            acct_norm = str(acct or "").strip().lower()
            if not acct_norm:
                print("未能识别新登录文件里的账号标识，已中止保存。")
                sys.exit(1)
            if acct_norm != expected:
                print("登录的账号与目标编号不一致，未覆盖原切片。请使用目标邮箱重新登录。")
                sys.exit(2)
            os.makedirs(os.path.dirname(lock_path), mode=0o700, exist_ok=True)
            os.makedirs(slice_dir, mode=0o700, exist_ok=True)
            lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_EX)
                dst = os.path.join(slice_dir, "auth.json")
                fd, tmp = tempfile.mkstemp(prefix=".tmp-", suffix=".json", dir=slice_dir)
                try:
                    os.fchmod(fd, 0o600)
                    with os.fdopen(fd, "wb") as f:
                        f.write(raw)
                        f.flush()
                        os.fsync(f.fileno())
                    os.replace(tmp, dst)
                except Exception:
                    try: os.remove(tmp)
                    except OSError: pass
                    raise
                meta_path = os.path.join(slice_dir, "meta.json")
                if os.path.isfile(meta_path) and isinstance(data.get("last_refresh"), str):
                    mtmp = None
                    try:
                        with open(meta_path, "r", encoding="utf-8") as rf:
                            meta = json.load(rf)
                        meta["lastRefresh"] = data["last_refresh"]
                        mfd, mtmp = tempfile.mkstemp(prefix=".tmp-", suffix=".json", dir=slice_dir)
                        os.fchmod(mfd, 0o600)
                        with os.fdopen(mfd, "w", encoding="utf-8") as mf:
                            json.dump(meta, mf, ensure_ascii=False, indent=2, sort_keys=True)
                            mf.flush()
                            os.fsync(mf.fileno())
                        os.replace(mtmp, meta_path)
                        mtmp = None
                    except Exception:
                        if mtmp:
                            try: os.remove(mtmp)
                            except OSError: pass
            finally:
                try: fcntl.flock(lock_fd, fcntl.LOCK_UN)
                except OSError: pass
                os.close(lock_fd)
            print("登录已安全保存到切片仓！现在可以关闭这个窗口，TokenGlass 会自动恢复状态和额度。")
            PY
            """
            let short = String(targetAcct.prefix(8))
            WakeRuntimeSupport.openLoginCommand(named: "login-codex-\(short).command", in: root, script: script)
            return
        }

        let script = """
        #!/bin/zsh
        clear
        echo "Codex 命令行登录（Tokei 自动唤醒与实时额度共用此登录）"
        echo "浏览器里完成授权后回到这里，看到登录成功就可以关掉这个窗口，Tokei 会自动恢复。"
        echo
        export PATH=\(quotedDir):/usr/local/bin:/opt/homebrew/bin:$PATH
        \(quotedCodex) login
        status=$?
        echo
        if [ $status -eq 0 ]; then
          echo "登录已完成！现在可以关闭这个窗口。"
        else
          echo "登录未完成（退出码 $status）。"
        fi
        """
        WakeRuntimeSupport.openLoginCommand(named: "login-codex.command", in: root, script: script)
    }

    /// 一次性迁移旧版 `~/.tokei/codex_autowake_state.json`。
    func loadLegacyStates() -> [WakeTargetID: WakeTargetState] {
        struct LegacyState: Decodable {
            var status: String?
            var nextCheck: Int?
            var lastKnownReset: Int?
            var idleSince: Int?
            var lastWakeAt: Int?
            var lastWakeOK: Bool?
            var failCount: Int?
            var failureNotified: Bool?
            var weekFullUntil: Int?
        }

        let url = TokeiPaths.legacyCodexWakeStateFile()
        guard let data = try? Data(contentsOf: url),
              let old = try? JSONDecoder().decode(LegacyState.self, from: data) else {
            return [:]
        }
        var state = WakeTargetState()
        state.nextCheck = old.nextCheck ?? 0
        state.lastKnownReset = old.lastKnownReset
        state.idleSince = old.idleSince
        state.lastWakeAt = old.lastWakeAt
        state.lastWakeOK = old.lastWakeOK
        state.failCount = old.failCount ?? 0
        state.failureNotified = old.failureNotified ?? false
        state.weekFullUntil = old.weekFullUntil
        switch old.status {
        case "active": state.phase = .active
        case "waiting": state.phase = .waitingGrace
        case "idle": state.phase = .idle
        case "weekFull": state.phase = .weekFull
        case "needsLogin": state.phase = .needsLogin
        case "error": state.phase = .error
        default: state.phase = .unknown
        }
        return [.codexDefault: state]
    }

    // MARK: - 隔离临时 CODEX_HOME 执行与令牌轮换回写

    private func baseEnvironment(codexHome: String) -> [String: String] {
        var env = ProcessInfo.processInfo.environment.filter { !Self.blockedEnvironment.contains($0.key) }
        env["CODEX_HOME"] = codexHome
        return env
    }

    private func runWithTargetCodexHome(
        target: WakeTargetDescriptor,
        binary: String,
        arguments: [String],
        timeout: TimeInterval
    ) -> (output: WakeProcessRunner.Output?, missingSlice: Bool) {
        guard let acctId = target.id.codexAccountId else {
            let env = baseEnvironment(codexHome: codexHomeURL.path)
            return (commandRunner(binary, arguments, env, workDirectory, timeout), false)
        }

        // 先在锁内判定是不是当前活跃账号；若是，直接走真实的 codexHomeURL。
        var stageDir: URL?
        var preRunBytes: Data?
        var runOnActiveHome = false
        let sliceDir = vaultDirURL.appendingPathComponent(acctId, isDirectory: true)
        let sliceAuthURL = sliceDir.appendingPathComponent("auth.json")

        do {
            try CodexAuthSwitcher.withAuthLock(lockFile: lockFileURL) {
                let activeId = CodexAuthSwitcher.inspectCurrentAuth(codexHome: codexHomeURL)?.accountId
                if activeId == acctId {
                    runOnActiveHome = true
                    return
                }
                guard FileManager.default.fileExists(atPath: sliceAuthURL.path),
                      let raw = try? Data(contentsOf: sliceAuthURL),
                      CodexAuthSwitcher.inspectAuthData(raw)?.accountId == acctId
                else {
                    return
                }
                try AtomicFileStore.ensurePrivateDirectory(wakeTempRoot)
                let tmp = wakeTempRoot.appendingPathComponent("\(acctId)-\(UUID().uuidString.prefix(8))", isDirectory: true)
                try AtomicFileStore.ensurePrivateDirectory(tmp)
                try AtomicFileStore.writePrivate(raw, to: tmp.appendingPathComponent("auth.json"), syncDirectory: false)
                stageDir = tmp
                preRunBytes = raw
            }
        } catch {
            return (nil, false)
        }

        if runOnActiveHome {
            let env = baseEnvironment(codexHome: codexHomeURL.path)
            return (commandRunner(binary, arguments, env, workDirectory, timeout), false)
        }

        guard let tempHome = stageDir, let initialBytes = preRunBytes else {
            return (nil, true)
        }

        defer {
            let postAuthURL = tempHome.appendingPathComponent("auth.json")
            if let postBytes = try? Data(contentsOf: postAuthURL),
               postBytes != initialBytes,
               let postIdentity = CodexAuthSwitcher.inspectAuthData(postBytes),
               postIdentity.accountId == acctId,
               Self.preservesRefreshToken(initial: initialBytes, updated: postBytes) {
                try? CodexAuthSwitcher.withAuthLock(lockFile: lockFileURL) {
                    let activeNow = CodexAuthSwitcher.inspectCurrentAuth(codexHome: codexHomeURL)?.accountId
                    guard activeNow != acctId else { return }
                    guard let currentDisk = try? Data(contentsOf: sliceAuthURL), currentDisk == initialBytes else {
                        return
                    }
                    try AtomicFileStore.ensurePrivateDirectory(sliceDir)
                    try AtomicFileStore.writePrivate(postBytes, to: sliceAuthURL, syncDirectory: true)
                    let metaURL = sliceDir.appendingPathComponent("meta.json")
                    if let metaData = try? Data(contentsOf: metaURL),
                       var meta = try? JSONDecoder().decode(CodexAuthSliceMeta.self, from: metaData),
                       let lastRefresh = postIdentity.lastRefresh {
                        meta.lastRefresh = lastRefresh
                        try? AtomicFileStore.writePrivateJSON(
                            meta,
                            to: metaURL,
                            outputFormatting: [.prettyPrinted, .sortedKeys],
                            syncDirectory: true
                        )
                    }
                }
            }
            try? FileManager.default.removeItem(at: tempHome)
        }

        let env = baseEnvironment(codexHome: tempHome.path)
        let output = commandRunner(binary, arguments, env, workDirectory, timeout)
        return (output, false)
    }

    private static func preservesRefreshToken(initial: Data, updated: Data) -> Bool {
        func hasRefreshToken(_ data: Data) -> Bool {
            guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
            let tokens = root["tokens"] as? [String: Any]
            if let rt = tokens?["refresh_token"] as? String, !rt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            if let rt = root["refresh_token"] as? String, !rt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            return false
        }
        if !hasRefreshToken(initial) { return true }
        return hasRefreshToken(updated)
    }

    private static func cleanupStaleTempDirs(in dir: URL) {
        let fm = FileManager.default
        guard let values = try? dir.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
              values.isSymbolicLink != true,
              values.isDirectory == true
        else { return }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names {
            try? fm.removeItem(at: dir.appendingPathComponent(name, isDirectory: true))
        }
    }
}
