import Darwin
import Foundation

/// 元数据：单个 Codex / ChatGPT 登录态切片的非敏感账号信息（不含任何令牌）。
public struct CodexAuthSliceMeta: Codable, Equatable, Sendable {
    public var accountId: String
    public var userId: String?
    public var email: String?
    public var plan: String?
    public var rendererOwnerHash: String?
    public var savedAt: Int
    public var lastRefresh: String?

    public init(
        accountId: String,
        userId: String? = nil,
        email: String? = nil,
        plan: String? = nil,
        rendererOwnerHash: String? = nil,
        savedAt: Int,
        lastRefresh: String? = nil
    ) {
        self.accountId = accountId
        self.userId = userId
        self.email = email
        self.plan = plan
        self.rendererOwnerHash = rendererOwnerHash
        self.savedAt = savedAt
        self.lastRefresh = lastRefresh
    }
}

/// 从 `auth.json` JWT 中间段提取的只读身份信息（不验签、不含令牌）。
public struct CodexAuthIdentity: Equatable, Sendable {
    public var accountId: String
    public var userId: String?
    public var email: String?
    public var plan: String?
    public var subscriptionUntil: Int?
    public var authMode: String?
    public var lastRefresh: String?

    public init(
        accountId: String,
        userId: String? = nil,
        email: String? = nil,
        plan: String? = nil,
        subscriptionUntil: Int? = nil,
        authMode: String? = nil,
        lastRefresh: String? = nil
    ) {
        self.accountId = accountId
        self.userId = userId
        self.email = email
        self.plan = plan
        self.subscriptionUntil = subscriptionUntil
        self.authMode = authMode
        self.lastRefresh = lastRefresh
    }
}

public enum CodexSwitchError: Error, Equatable {
    case invalidAccountId
    case authMissing
    case authUnreadable
    case notSignedIn
    case unsupportedKeyringMode
    case thirdPartyProviderActive(String)
    case sliceNotFound(String)
    case sliceCorrupted(String)
    case backupMissing
    case lockFailed(String)
    case ioFailed(String)

    public var localizedDescriptionZh: String {
        switch self {
        case .invalidAccountId:
            return "账号标识无效"
        case .authMissing:
            return "找不到 Codex 登录文件"
        case .authUnreadable:
            return "无法读取 Codex 登录文件"
        case .notSignedIn:
            return "Codex 当前未登录 ChatGPT 官方账号，无法保存登录状态"
        case .unsupportedKeyringMode:
            return "检测到 Codex 已启用系统钥匙串存登录（cli_auth_credentials_store = \"keyring\"），暂不支持自动换号；改回默认文件模式后即可使用"
        case .thirdPartyProviderActive(let provider):
            return "检测到当前正在使用第三方服务（\(provider)），请先切回官方 OpenAI 再换号"
        case .sliceNotFound:
            return "尚未保存目标账号的登录状态，请先添加并登录"
        case .sliceCorrupted:
            return "目标账号的登录文件已损坏，请点「重新登录」"
        case .backupMissing:
            return "找不到可恢复的备份目录"
        case .lockFailed(let detail):
            return "获取登录文件锁失败：\(detail)"
        case .ioFailed(let detail):
            return "读写登录文件失败：\(detail)"
        }
    }
}

/// Codex / ChatGPT 官方 OAuth 登录态热切换纯逻辑（仅读写本机文件，不触网、不调 `codex logout`）。
/// 调用方须在切换桌面端登录文件前确保 `com.openai.codex` 及独立终端 `codex` 会话已完全退出。
public enum CodexAuthSwitcher {
    public static let defaultBackupKeep = 10
    private static let authClaimKey = "https://api.openai.com/auth"

    // MARK: - 跨进程文件锁（Swift 与 Python 采集器共用同一把 flock）

    public static func withAuthLock<T>(
        lockFile: URL = TokeiPaths.codexAuthMutationLockFile(),
        _ body: () throws -> T
    ) throws -> T {
        do {
            try AtomicFileStore.ensurePrivateDirectory(lockFile.deletingLastPathComponent())
        } catch {
            throw CodexSwitchError.lockFailed(error.localizedDescription)
        }
        let fd = Darwin.open(lockFile.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            throw CodexSwitchError.lockFailed("无法打开锁文件（errno=\(errno)）")
        }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX) == 0 else {
            throw CodexSwitchError.lockFailed("加锁失败（errno=\(errno)）")
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }

    // MARK: - 账号标识校验

    public static func isSafeAccountId(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.count <= 128 else { return false }
        if s == "." || s == ".." || s.contains("/") || s.contains("\\") || s.contains("..") {
            return false
        }
        return s.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }
    }

    public static func normalizedId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return isSafeAccountId(s) ? s : nil
    }

    // MARK: - config.toml 环境守卫

    private static func topLevelConfigValue(named key: String, codexHome: URL) -> String? {
        let cfgURL = codexHome.appendingPathComponent("config.toml")
        guard let data = try? Data(contentsOf: cfgURL),
              let text = String(data: data.prefix(64 * 1024), encoding: .utf8)
        else { return nil }
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if trimmed.hasPrefix("[") { break } // 进入段后不再是顶层配置
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let lhs = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
            guard lhs == key else { continue }
            var rhs = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if let quote = rhs.first, quote == "\"" || quote == "'" {
                let afterOpen = rhs.index(after: rhs.startIndex)
                if let close = rhs[afterOpen...].firstIndex(of: quote) {
                    return String(rhs[afterOpen..<close]).trimmingCharacters(in: .whitespaces)
                }
            }
            if let hash = rhs.firstIndex(of: "#") {
                rhs = rhs[..<hash].trimmingCharacters(in: .whitespaces)
            }
            let cleaned = rhs.trimmingCharacters(in: .whitespaces)
            return cleaned.isEmpty ? nil : cleaned
        }
        return nil
    }

    public static func usesKeyringAuthStore(codexHome: URL = TokeiPaths.codexHomeDir()) -> Bool {
        topLevelConfigValue(named: "cli_auth_credentials_store", codexHome: codexHome)?.lowercased() == "keyring"
    }

    public static func thirdPartyModelProvider(codexHome: URL = TokeiPaths.codexHomeDir()) -> String? {
        guard let provider = topLevelConfigValue(named: "model_provider", codexHome: codexHome),
              !provider.isEmpty,
              provider.lowercased() != "openai"
        else { return nil }
        return provider
    }

    // MARK: - JWT 声明与身份读取（只读、不验签、不输出令牌）

    public static func jwtClaims(_ token: String?) -> [String: Any]? {
        guard let token, !token.isEmpty else { return nil }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: b64),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        return obj
    }

    public static func inspectAuthData(_ data: Data) -> CodexAuthIdentity? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let authMode = (root["auth_mode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if authMode?.lowercased() == "apikey" { return nil }
        let tokens = (root["tokens"] as? [String: Any]) ?? [:]

        func pickString(_ names: [String]) -> String? {
            for source in [tokens, root] {
                for name in names {
                    if let s = source[name] as? String, !s.isEmpty {
                        return s
                    }
                }
            }
            return nil
        }

        guard let accessToken = pickString(["access_token", "accessToken"]) else { return nil }
        let idToken = pickString(["id_token", "idToken"])
        let accessClaims = jwtClaims(accessToken) ?? [:]
        let idClaims = jwtClaims(idToken) ?? [:]
        let accessAuth = (accessClaims[authClaimKey] as? [String: Any]) ?? [:]
        let idAuth = (idClaims[authClaimKey] as? [String: Any]) ?? [:]

        let rawAccountId = pickString(["account_id", "accountId"])
            ?? (accessAuth["chatgpt_account_id"] as? String)
            ?? (idAuth["chatgpt_account_id"] as? String)
        guard let accountId = normalizedId(rawAccountId) else { return nil }

        let userId = (accessAuth["chatgpt_user_id"] as? String)
            ?? (idAuth["chatgpt_user_id"] as? String)
            ?? (idClaims["sub"] as? String)
            ?? (accessClaims["sub"] as? String)
        let rawEmail = (idClaims["email"] as? String) ?? (accessClaims["email"] as? String)
        let email = rawEmail.flatMap { $0.contains("@") ? $0 : nil }
        let plan = (accessAuth["chatgpt_plan_type"] as? String) ?? (idAuth["chatgpt_plan_type"] as? String)
        let untilText = (idAuth["chatgpt_subscription_active_until"] as? String)
            ?? (accessAuth["chatgpt_subscription_active_until"] as? String)
        let subscriptionUntil = untilText.flatMap(parseISODateEpoch)
        let lastRefresh = (root["last_refresh"] as? String)

        return CodexAuthIdentity(
            accountId: accountId,
            userId: userId,
            email: email,
            plan: plan,
            subscriptionUntil: subscriptionUntil,
            authMode: authMode,
            lastRefresh: lastRefresh
        )
    }

    public static func inspectCurrentAuth(codexHome: URL = TokeiPaths.codexHomeDir()) -> CodexAuthIdentity? {
        let authURL = codexHome.appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: authURL) else { return nil }
        return inspectAuthData(data)
    }

    // MARK: - 切片库枚举

    public static func listSlices(vaultDir: URL = TokeiPaths.codexSwitchVaultDir()) -> [String: CodexAuthSliceMeta] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: vaultDir.path) else { return [:] }
        var result: [String: CodexAuthSliceMeta] = [:]
        for name in entries where !name.hasPrefix(".") {
            guard let acct = normalizedId(name) else { continue }
            let dir = vaultDir.appendingPathComponent(name, isDirectory: true)
            let authURL = dir.appendingPathComponent("auth.json")
            guard let authData = try? Data(contentsOf: authURL),
                  let identity = inspectAuthData(authData),
                  identity.accountId == acct
            else { continue }
            let metaURL = dir.appendingPathComponent("meta.json")
            if let metaData = try? Data(contentsOf: metaURL),
               var meta = try? JSONDecoder().decode(CodexAuthSliceMeta.self, from: metaData) {
                meta.accountId = acct
                if meta.email == nil { meta.email = identity.email }
                if meta.plan == nil { meta.plan = identity.plan }
                if meta.userId == nil { meta.userId = identity.userId }
                if meta.lastRefresh == nil { meta.lastRefresh = identity.lastRefresh }
                result[acct] = meta
            } else {
                let mtime = (try? fm.attributesOfItem(atPath: authURL.path)[.modificationDate] as? Date)
                    .map { Int($0.timeIntervalSince1970) } ?? 0
                result[acct] = CodexAuthSliceMeta(
                    accountId: acct,
                    userId: identity.userId,
                    email: identity.email,
                    plan: identity.plan,
                    rendererOwnerHash: nil,
                    savedAt: mtime,
                    lastRefresh: identity.lastRefresh
                )
            }
        }
        return result
    }

    // MARK: - 备份 / 保存 / 准备录入 / 还原 / 移除 / 回滚

    @discardableResult
    public static func backup(
        codexHome: URL = TokeiPaths.codexHomeDir(),
        backupsDir: URL = TokeiPaths.codexSwitchBackupsDir(),
        now: Int = Int(Date().timeIntervalSince1970),
        keep: Int = defaultBackupKeep
    ) throws -> URL {
        do {
            try AtomicFileStore.ensurePrivateDirectory(backupsDir)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let stamp = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(now)))
            let suffix = String(UUID().uuidString.prefix(6)).lowercased()
            let dst = backupsDir.appendingPathComponent("backup-\(stamp)-\(suffix)", isDirectory: true)
            try AtomicFileStore.ensurePrivateDirectory(dst)

            let srcAuth = codexHome.appendingPathComponent("auth.json")
            if FileManager.default.fileExists(atPath: srcAuth.path) {
                let data = try Data(contentsOf: srcAuth)
                try AtomicFileStore.writePrivate(data, to: dst.appendingPathComponent("auth.json"), syncDirectory: false)
            }
            pruneBackups(in: backupsDir, keep: keep)
            return dst
        } catch let e as CodexSwitchError {
            throw e
        } catch {
            throw CodexSwitchError.ioFailed(error.localizedDescription)
        }
    }

    /// 保存当前 `~/.codex/auth.json` 到私密切片仓，**完整保留原始 JSON**（含 `auth_mode`、`login_owner_id`、`oauth_provenance` 等）。
    @discardableResult
    public static func saveCurrent(
        codexHome: URL = TokeiPaths.codexHomeDir(),
        vaultDir: URL = TokeiPaths.codexSwitchVaultDir(),
        rendererOwnerHash: String? = nil,
        now: Int = Int(Date().timeIntervalSince1970)
    ) throws -> CodexAuthSliceMeta {
        if usesKeyringAuthStore(codexHome: codexHome) {
            throw CodexSwitchError.unsupportedKeyringMode
        }
        let authURL = codexHome.appendingPathComponent("auth.json")
        let fm = FileManager.default
        guard fm.fileExists(atPath: authURL.path) else {
            throw CodexSwitchError.authMissing
        }
        guard let rawData = try? Data(contentsOf: authURL) else {
            throw CodexSwitchError.authUnreadable
        }
        guard let identity = inspectAuthData(rawData) else {
            throw CodexSwitchError.notSignedIn
        }

        let acct = identity.accountId
        let existingMetaURL = vaultDir
            .appendingPathComponent(acct, isDirectory: true)
            .appendingPathComponent("meta.json")
        let existingOwner = (try? Data(contentsOf: existingMetaURL))
            .flatMap { try? JSONDecoder().decode(CodexAuthSliceMeta.self, from: $0) }?
            .rendererOwnerHash
        let mergedOwner = (rendererOwnerHash?.isEmpty == false) ? rendererOwnerHash : existingOwner

        do {
            try AtomicFileStore.ensurePrivateDirectory(vaultDir)
            let target = vaultDir.appendingPathComponent(acct, isDirectory: true)
            try AtomicFileStore.ensurePrivateDirectory(target)

            try AtomicFileStore.writePrivate(rawData, to: target.appendingPathComponent("auth.json"), syncDirectory: true)
            let meta = CodexAuthSliceMeta(
                accountId: acct,
                userId: identity.userId,
                email: identity.email,
                plan: identity.plan,
                rendererOwnerHash: mergedOwner,
                savedAt: now,
                lastRefresh: identity.lastRefresh
            )
            try AtomicFileStore.writePrivateJSON(
                meta,
                to: target.appendingPathComponent("meta.json"),
                outputFormatting: [.prettyPrinted, .sortedKeys],
                syncDirectory: true
            )
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
            return meta
        } catch let e as CodexSwitchError {
            throw e
        } catch {
            throw CodexSwitchError.ioFailed(error.localizedDescription)
        }
    }

    /// 准备首次添加或重新登录：先备份；若当前有合法 OAuth 登录则先保存切片（绝不触发 `/logout`），再移除本地 `auth.json`。
    public static func prepareCapture(
        codexHome: URL = TokeiPaths.codexHomeDir(),
        vaultDir: URL = TokeiPaths.codexSwitchVaultDir(),
        backupsDir: URL = TokeiPaths.codexSwitchBackupsDir(),
        rendererOwnerHash: String? = nil,
        now: Int = Int(Date().timeIntervalSince1970)
    ) throws -> (backupURL: URL, savedAccountId: String?) {
        if usesKeyringAuthStore(codexHome: codexHome) {
            throw CodexSwitchError.unsupportedKeyringMode
        }
        let bk = try backup(codexHome: codexHome, backupsDir: backupsDir, now: now)
        var savedAccountId: String?
        if inspectCurrentAuth(codexHome: codexHome) != nil {
            let meta = try saveCurrent(
                codexHome: codexHome,
                vaultDir: vaultDir,
                rendererOwnerHash: rendererOwnerHash,
                now: now
            )
            savedAccountId = meta.accountId
        }
        let authURL = codexHome.appendingPathComponent("auth.json")
        if FileManager.default.fileExists(atPath: authURL.path) {
            do {
                try FileManager.default.removeItem(at: authURL)
            } catch {
                throw CodexSwitchError.ioFailed(error.localizedDescription)
            }
        }
        return (bk, savedAccountId)
    }

    public static func restore(
        accountId rawAccountId: String,
        codexHome: URL = TokeiPaths.codexHomeDir(),
        vaultDir: URL = TokeiPaths.codexSwitchVaultDir()
    ) throws {
        if usesKeyringAuthStore(codexHome: codexHome) {
            throw CodexSwitchError.unsupportedKeyringMode
        }
        guard let acct = normalizedId(rawAccountId) else {
            throw CodexSwitchError.invalidAccountId
        }
        let sliceAuth = vaultDir
            .appendingPathComponent(acct, isDirectory: true)
            .appendingPathComponent("auth.json")
        guard FileManager.default.fileExists(atPath: sliceAuth.path) else {
            throw CodexSwitchError.sliceNotFound(acct)
        }
        guard let rawData = try? Data(contentsOf: sliceAuth),
              let identity = inspectAuthData(rawData),
              identity.accountId == acct
        else {
            throw CodexSwitchError.sliceCorrupted(acct)
        }
        do {
            try AtomicFileStore.writePrivate(
                rawData,
                to: codexHome.appendingPathComponent("auth.json"),
                createParentDirectory: true,
                syncDirectory: true
            )
        } catch {
            throw CodexSwitchError.ioFailed(error.localizedDescription)
        }
    }

    public static func removeSlice(
        accountId rawAccountId: String,
        vaultDir: URL = TokeiPaths.codexSwitchVaultDir()
    ) throws {
        guard let acct = normalizedId(rawAccountId) else {
            throw CodexSwitchError.invalidAccountId
        }
        let target = vaultDir.appendingPathComponent(acct, isDirectory: true)
        guard FileManager.default.fileExists(atPath: target.path) else { return }
        do {
            try FileManager.default.removeItem(at: target)
        } catch {
            throw CodexSwitchError.ioFailed(error.localizedDescription)
        }
    }

    public static func rollback(
        from backupDir: URL,
        codexHome: URL = TokeiPaths.codexHomeDir()
    ) throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: backupDir.path, isDirectory: &isDir), isDir.boolValue else {
            throw CodexSwitchError.backupMissing
        }
        let backupAuth = backupDir.appendingPathComponent("auth.json")
        let targetAuth = codexHome.appendingPathComponent("auth.json")
        do {
            if fm.fileExists(atPath: backupAuth.path) {
                let data = try Data(contentsOf: backupAuth)
                try AtomicFileStore.writePrivate(data, to: targetAuth, createParentDirectory: true, syncDirectory: true)
            } else if fm.fileExists(atPath: targetAuth.path) {
                try fm.removeItem(at: targetAuth)
            }
        } catch {
            throw CodexSwitchError.ioFailed(error.localizedDescription)
        }
    }

    // MARK: - 内部辅助

    private static func parseISODateEpoch(_ text: String) -> Int? {
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = isoFrac.date(from: text) { return Int(d.timeIntervalSince1970) }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: text) { return Int(d.timeIntervalSince1970) }
        return nil
    }

    private static func pruneBackups(in backupsDir: URL, keep: Int) {
        guard keep > 0 else { return }
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: backupsDir.path) else { return }
        let dirs = names.filter { $0.hasPrefix("backup-") }.sorted(by: >)
        guard dirs.count > keep else { return }
        for old in dirs.dropFirst(keep) {
            try? fm.removeItem(at: backupsDir.appendingPathComponent(old, isDirectory: true))
        }
    }
}
