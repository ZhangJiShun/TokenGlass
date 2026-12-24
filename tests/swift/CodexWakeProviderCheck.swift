import CryptoKit
import Foundation

// 轻量桩：仅用于独立编译测试真实 `CodexWakeProvider.swift` 的多账号发现、隔离临时目录执行与令牌轮换回写逻辑。
func L(_ key: String, _ args: String...) -> String {
    var result = key
    for arg in args {
        if let r = result.range(of: "%@") { result.replaceSubrange(r, with: arg) }
    }
    return result
}

enum WakeProcessRunner {
    struct Output {
        var status: Int32
        var text: String
    }
    static let defaultTimeout: TimeInterval = 30
    static func locateCodex() -> String? { "/usr/local/bin/codex" }
    static func run(executable: String, arguments: [String], environment: [String: String], workingDirectory: URL, timeout: TimeInterval) -> Output? {
        nil
    }
}

enum WakeRuntimeSupport {
    static var lastScript: (name: String, dir: URL, content: String)?
    static func openLoginCommand(named name: String, in dir: URL, script: String) {
        lastScript = (name, dir, script)
    }
}

enum WakeActivityProbeTool { case codex }
final class WakeActivityProbe {
    init(tool: WakeActivityProbeTool) {}
    func hasActivity(after epoch: Int) -> Bool { false }
}

struct CodexAccountEntryStub {
    var number: Int
    var email: String?
}
struct CodexAccountRegistryStub {
    var accounts: [String: CodexAccountEntryStub] = [:]
}
enum CodexAccounts {
    static func load() -> CodexAccountRegistryStub { CodexAccountRegistryStub() }
}

private func makeJWT(_ payload: [String: Any]) -> String {
    let hdr = Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    let body = (try! JSONSerialization.data(withJSONObject: payload)).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    return "\(hdr).\(body).sig"
}

private func makeAuthJSON(accountId: String, email: String, refreshToken: String, ownerId: String = "owner-keep") -> Data {
    let idTok = makeJWT([
        "email": email,
        "https://api.openai.com/auth": [
            "chatgpt_account_id": accountId,
            "chatgpt_plan_type": "plus",
        ],
    ])
    let accTok = makeJWT([
        "exp": 1_900_000_000,
        "https://api.openai.com/auth": [
            "chatgpt_account_id": accountId,
            "chatgpt_plan_type": "plus",
        ],
    ])
    let obj: [String: Any] = [
        "auth_mode": "chatgpt",
        "last_refresh": "2026-12-24T00:00:00Z",
        "tokens": [
            "id_token": idTok,
            "access_token": accTok,
            "refresh_token": refreshToken,
            "account_id": accountId,
            "login_owner_id": ownerId,
            "oauth_provenance": ["issuer": "https://auth.openai.com"],
        ],
    ]
    return try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
}

@main
struct CodexWakeProviderCheck {
    static var failures = 0
    static func check(_ cond: Bool, _ msg: String, line: Int = #line) {
        if !cond { failures += 1; print("FAIL(line \(line)): \(msg)") }
    }

    static func main() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("codex-wake-provider-check-\(UUID().uuidString)", isDirectory: true)
        let wakeRoot = tmpRoot.appendingPathComponent("wake-root", isDirectory: true)
        let codexHome = tmpRoot.appendingPathComponent("codex-home", isDirectory: true)
        let vaultDir = tmpRoot.appendingPathComponent("vault", isDirectory: true)
        let stateDir = tmpRoot.appendingPathComponent("state", isDirectory: true)
        let lockFile = stateDir.appendingPathComponent("codex-auth.lock")
        defer { try? fm.removeItem(at: tmpRoot) }

        for d in [wakeRoot, codexHome, vaultDir, stateDir] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let acctA = "11111111-1111-1111-1111-111111111111"
        let acctB = "22222222-2222-2222-2222-222222222222"
        let authA = makeAuthJSON(accountId: acctA, email: "a@example.com", refreshToken: "rt-a-live", ownerId: "owner-a")
        let authB = makeAuthJSON(accountId: acctB, email: "b@example.com", refreshToken: "rt-b-old", ownerId: "owner-b")
        let authBRefreshed = makeAuthJSON(accountId: acctB, email: "b@example.com", refreshToken: "rt-b-new", ownerId: "owner-b")

        try AtomicFileStore.writePrivate(authA, to: codexHome.appendingPathComponent("auth.json"), syncDirectory: false)
        let sliceBDir = vaultDir.appendingPathComponent(acctB, isDirectory: true)
        try AtomicFileStore.ensurePrivateDirectory(sliceBDir)
        try AtomicFileStore.writePrivate(authB, to: sliceBDir.appendingPathComponent("auth.json"), syncDirectory: false)
        let metaB = CodexAuthSliceMeta(accountId: acctB, userId: "u-b", email: "b@example.com", plan: "plus", rendererOwnerHash: "owner-hash-b", savedAt: 100, lastRefresh: "2026-12-23T00:00:00Z")
        try AtomicFileStore.writePrivateJSON(metaB, to: sliceBDir.appendingPathComponent("meta.json"), syncDirectory: false)

        // 1. 单账号模式保持 .codexDefault
        var registered = [CodexWakeProvider.AccountEntrySnapshot(accountId: acctA, number: 1, email: "a@example.com")]
        var capturedEnvs: [[String: String]] = []
        var onRun: ((String, [String: String]) -> Void)?
        var nextOutput = WakeProcessRunner.Output(
            status: 0,
            text: """
            {"type":"item.completed","item":{"type":"agent_message","text":"ok"}}
            {"type":"turn.completed"}
            """
        )

        let provider = CodexWakeProvider(
            root: wakeRoot,
            codexHomeURL: codexHome,
            vaultDirURL: vaultDir,
            lockFileURL: lockFile,
            stateDirURL: stateDir,
            accountsProvider: { registered },
            activityChecker: { _ in true },
            commandRunner: { _, args, env, _, _ in
                capturedEnvs.append(env)
                if let tempHome = env["CODEX_HOME"] {
                    onRun?(tempHome, env)
                }
                _ = args
                return nextOutput
            }
        )

        let singleTargets = provider.discoverTargets()
        check(singleTargets.count == 1 && singleTargets[0].id == .codexDefault, "single account keeps codexDefault")

        // 2. 双账号模式按编号返回 .codex(accountId:)，对调编号后 ID 不变顺序更新
        registered = [
            CodexWakeProvider.AccountEntrySnapshot(accountId: acctA, number: 1, email: "a@example.com"),
            CodexWakeProvider.AccountEntrySnapshot(accountId: acctB, number: 2, email: "b@example.com"),
        ]
        var dualTargets = provider.discoverTargets()
        check(dualTargets.count == 2, "two accounts discovered")
        check(dualTargets[0].id == .codex(accountId: acctA) && dualTargets[0].configDir == codexHome.path, "active account uses codexHome")
        check(dualTargets[1].id == .codex(accountId: acctB) && dualTargets[1].configDir == sliceBDir.path, "signed-out account points to slice dir")

        // 监听目录仅包含 codexHome 和切片子目录，不包含 stateDir 根目录
        let watched = provider.watchedAuthDirectories()
        check(watched.contains(codexHome.path) && watched.contains(sliceBDir.path) && !watched.contains(stateDir.path) && !watched.contains(wakeRoot.path), "watchedAuthDirectories strictly scoped")

        // 对调编号：ID 稳定、顺序翻转
        registered[0].number = 2
        registered[1].number = 1
        let swappedTargets = provider.discoverTargets()
        check(swappedTargets[0].id == .codex(accountId: acctB) && swappedTargets[0].displayOrder == 1, "swapped numbering updates order while keeping ID")
        let targetA = swappedTargets[1]
        let targetB = swappedTargets[0]

        // 3. 活跃度隔离：未登录号不受活跃号近期聊天干扰
        check(provider.hasRecentLocalActivity(for: targetA, after: 0) == true, "active account checks activity probe")
        check(provider.hasRecentLocalActivity(for: targetB, after: 0) == false, "signed-out account ignores active account activity")

        // 4. 未登录号唤醒在私密临时 CODEX_HOME 中执行，令牌轮换加锁原子回写切片，不碰活跃 auth.json，退出后销毁临时目录
        var usedTempHome: String?
        onRun = { tempHome, env in
            usedTempHome = tempHome
            check(tempHome != codexHome.path && tempHome != sliceBDir.path, "signed-out wake uses isolated temp CODEX_HOME")
            check(env["OPENAI_API_KEY"] == nil && env["OPENAI_BASE_URL"] == nil && env["CODEX_API_KEY"] == nil, "API key env vars stripped")
            // 模拟 codex CLI 在执行中刷新了 refresh_token
            try? AtomicFileStore.writePrivate(authBRefreshed, to: URL(fileURLWithPath: tempHome).appendingPathComponent("auth.json"), syncDirectory: false)
        }
        let outcome = provider.executeWake(target: targetB, binary: "/usr/local/bin/codex", now: 1_800_000_000)
        if case .ok = outcome {} else { check(false, "signed-out wake succeeded") }
        if let usedTempHome {
            check(!fm.fileExists(atPath: usedTempHome), "temp CODEX_HOME deleted after wake")
        } else {
            check(false, "captured temp CODEX_HOME path")
        }
        let activeAfter = try Data(contentsOf: codexHome.appendingPathComponent("auth.json"))
        check(activeAfter == authA, "active auth.json untouched")
        let sliceBAfter = try Data(contentsOf: sliceBDir.appendingPathComponent("auth.json"))
        check(sliceBAfter == authBRefreshed, "rotated refresh_token written back to slice B")
        let sliceBMode = (try fm.attributesOfItem(atPath: sliceBDir.appendingPathComponent("auth.json").path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
        check((sliceBMode & 0o777) == 0o600, "rotated slice keeps 0600 permissions")

        // 5. 若执行期间外部已修改切片，绝不覆盖外部更新
        let authBExternal = makeAuthJSON(accountId: acctB, email: "b@example.com", refreshToken: "rt-b-external", ownerId: "owner-b")
        onRun = { tempHome, _ in
            try? AtomicFileStore.writePrivate(authBExternal, to: sliceBDir.appendingPathComponent("auth.json"), syncDirectory: false)
            let staleRefresh = makeAuthJSON(accountId: acctB, email: "b@example.com", refreshToken: "rt-b-stale-race", ownerId: "owner-b")
            try? AtomicFileStore.writePrivate(staleRefresh, to: URL(fileURLWithPath: tempHome).appendingPathComponent("auth.json"), syncDirectory: false)
        }
        _ = provider.executeWake(target: targetB, binary: "/usr/local/bin/codex", now: 1_800_000_100)
        let sliceBAfterRace = try Data(contentsOf: sliceBDir.appendingPathComponent("auth.json"))
        check(sliceBAfterRace == authBExternal, "external slice update is never overwritten")

        // 6. 若唤醒期间该账号已切回活跃账号，绝不回写旧切片
        let authBPreserved = makeAuthJSON(accountId: acctB, email: "b@example.com", refreshToken: "rt-b-preserved", ownerId: "owner-b")
        try AtomicFileStore.writePrivate(authBPreserved, to: sliceBDir.appendingPathComponent("auth.json"), syncDirectory: false)
        onRun = { tempHome, _ in
            try? AtomicFileStore.writePrivate(authBExternal, to: codexHome.appendingPathComponent("auth.json"), syncDirectory: false)
            let rotated = makeAuthJSON(accountId: acctB, email: "b@example.com", refreshToken: "rt-b-should-skip", ownerId: "owner-b")
            try? AtomicFileStore.writePrivate(rotated, to: URL(fileURLWithPath: tempHome).appendingPathComponent("auth.json"), syncDirectory: false)
        }
        _ = provider.executeWake(target: targetB, binary: "/usr/local/bin/codex", now: 1_800_000_200)
        let sliceBAfterSwitch = try Data(contentsOf: sliceBDir.appendingPathComponent("auth.json"))
        check(sliceBAfterSwitch == authBPreserved, "does not overwrite slice if account became active mid-wake")
        // 还原活跃 A 以便测试缓存清理
        try AtomicFileStore.writePrivate(authA, to: codexHome.appendingPathComponent("auth.json"), syncDirectory: false)

        // 7. didExecuteWake(.ok) 仅清理目标账号对应的额度缓存
        let activeCache = stateDir.appendingPathComponent("codex_quota_cache.json")
        let bPrefix = CodexWakeProvider.cachePrefix(forAccountId: acctB)
        let bCache = stateDir.appendingPathComponent("codex_quota_cache_\(bPrefix).json")
        try Data("{}".utf8).write(to: activeCache)
        try Data("{}".utf8).write(to: bCache)
        provider.didExecuteWake(target: targetB, outcome: .ok(reading: nil, estimatedReset: nil, confirmMethod: "codex-reply"), now: 1_800_000_300)
        check(fm.fileExists(atPath: activeCache.path), "active cache kept when waking signed-out account")
        check(!fm.fileExists(atPath: bCache.path), "signed-out account cache cleared after ok wake")

        try Data("{}".utf8).write(to: bCache)
        provider.didExecuteWake(target: targetA, outcome: .ok(reading: nil, estimatedReset: nil, confirmMethod: "codex-reply"), now: 1_800_000_400)
        check(!fm.fileExists(atPath: activeCache.path), "active cache cleared after active account ok wake")
        check(fm.fileExists(atPath: bCache.path), "signed-out cache kept when waking active account")

        // 8. 未登录账号终端重登脚本使用隔离临时 CODEX_HOME、account_id 校验与 flock
        provider.openLoginTerminal(target: targetB, emailHint: "b@example.com")
        let script = WakeRuntimeSupport.lastScript?.content ?? ""
        check(script.contains("mktemp -d") && script.contains("CODEX_HOME=\"$TMPHOME\"") && script.contains("fcntl.flock"), "relogin script isolates CODEX_HOME and uses flock")
        check(script.contains("python3 -I -") && script.contains("EXIT INT TERM HUP") && script.contains("|| exit 1"), "relogin script uses isolated python and HUP cleanup")
        check(script.contains("if acct_norm != expected:"), "relogin script refuses mismatched account_id")

        // 9. probeAuth 对未登录号也走隔离临时 CODEX_HOME
        nextOutput = WakeProcessRunner.Output(status: 0, text: "Logged in using ChatGPT\n")
        var probeTempHome: String?
        onRun = { tempHome, _ in probeTempHome = tempHome }
        let probe = provider.probeAuth(target: targetB, binary: "/usr/local/bin/codex")
        check(probe == .valid(email: nil, accountId: nil, expiresAt: nil), "probeAuth returns valid for signed-out slice")
        if let probeTempHome {
            check(probeTempHome != codexHome.path && !fm.fileExists(atPath: probeTempHome), "probeAuth uses and cleans isolated temp CODEX_HOME")
        } else {
            check(false, "probeAuth did not run with temp CODEX_HOME")
        }

        if failures > 0 { exit(1) }
        print("codex wake provider checks passed")
    }
}
