import Foundation

/// 单个 Codex / ChatGPT 账号的非敏感本地记录（存 `~/.tokei/codex_accounts.json`，不含任何令牌）。
struct CodexAccountEntry: Codable, Equatable {
    var number: Int
    var email: String?
    var plan: String?
    var p5: Double?
    var r5: Int?
    var p5Stale: Bool?
    var pw: Double?
    var rw: Int?
    var pwStale: Bool?
    var qUpdated: Int?
    var subscriptionUntil: Int?
    var resetCards: CodexResetCardSet?
    var loginExpired: Bool?
    var rendererOwnerHash: String?
}

struct CodexAccountSwitch: Codable, Equatable {
    var t: Int
    var accountId: String
}

struct CodexAccountRegistry: Codable, Equatable {
    var version = 1
    /// 键是小写 `account_id`。
    var accounts: [String: CodexAccountEntry] = [:]
    /// 换号时间线，按时间升序。
    var timeline: [CodexAccountSwitch] = []
    var activeAccountId: String?

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        accounts = try c.decodeIfPresent([String: CodexAccountEntry].self, forKey: .accounts) ?? [:]
        timeline = try c.decodeIfPresent([CodexAccountSwitch].self, forKey: .timeline) ?? []
        activeAccountId = try c.decodeIfPresent(String.self, forKey: .activeAccountId)
    }
}

/// Codex 多账号注册表与展示组装逻辑（镜像 `ClaudeAccounts`，零令牌存储）。
enum CodexAccounts {
    static var storageURL: URL {
        TokeiPaths.codexAccountsFile()
    }

    private static let writeLock = NSLock()
    private static let cacheLock = NSLock()

    private struct CacheKey: Equatable {
        let path: String
        let modified: Date?
        let size: UInt64?
    }

    private struct CacheEntry {
        let key: CacheKey
        let registry: CodexAccountRegistry
        let unreadable: Bool
    }

    private static var loadCache: CacheEntry?

    private static func cacheKey(for url: URL) -> CacheKey {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) {
            return CacheKey(
                path: url.path,
                modified: attrs[.modificationDate] as? Date,
                size: (attrs[.size] as? NSNumber)?.uint64Value
            )
        }
        return CacheKey(path: url.path, modified: nil, size: nil)
    }

    static func load() -> CodexAccountRegistry {
        loadChecked().registry
    }

    private static func loadChecked() -> (registry: CodexAccountRegistry, unreadable: Bool) {
        let url = storageURL
        let key = cacheKey(for: url)
        cacheLock.lock()
        if let cached = loadCache, cached.key == key {
            cacheLock.unlock()
            return (cached.registry, cached.unreadable)
        }
        cacheLock.unlock()

        let result: (CodexAccountRegistry, Bool)
        if let data = try? Data(contentsOf: url) {
            if let value = try? JSONDecoder().decode(CodexAccountRegistry.self, from: data),
               value.version == 1 {
                result = (value, false)
            } else {
                result = (CodexAccountRegistry(), true)
            }
        } else {
            result = (CodexAccountRegistry(), false)
        }

        cacheLock.lock()
        loadCache = CacheEntry(key: key, registry: result.0, unreadable: result.1)
        cacheLock.unlock()
        return result
    }

    @discardableResult
    static func mutate(_ body: (inout CodexAccountRegistry) -> Bool) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        var (registry, unreadable) = loadChecked()
        guard body(&registry) else { return false }
        if unreadable {
            let url = storageURL
            let backup = url.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.moveItem(at: url, to: backup)
        }
        save(registry)
        return true
    }

    static func save(_ registry: CodexAccountRegistry) {
        let url = storageURL
        do {
            try AtomicFileStore.writePrivateJSON(registry, to: url, outputFormatting: [.sortedKeys], syncDirectory: false)
            let key = cacheKey(for: url)
            cacheLock.lock()
            loadCache = CacheEntry(key: key, registry: registry, unreadable: false)
            cacheLock.unlock()
        } catch {
            cacheLock.lock()
            loadCache = nil
            cacheLock.unlock()
            TokeiLog.error("Codex accounts", "write failed: \(error)")
        }
    }

    // MARK: - 纯修改操作

    @discardableResult
    static func ensureEntry(
        accountId rawId: String,
        email: String? = nil,
        plan: String? = nil,
        rendererOwnerHash: String? = nil,
        in registry: inout CodexAccountRegistry
    ) -> Bool {
        guard let id = CodexAuthSwitcher.normalizedId(rawId) else { return false }
        let before = registry.accounts[id]
        var entry = before ?? CodexAccountEntry(number: nextNumber(in: registry))
        if let email = trimmedNonEmpty(email) { entry.email = email }
        if let plan = trimmedNonEmpty(plan) { entry.plan = plan }
        if let owner = trimmedNonEmpty(rendererOwnerHash) { entry.rendererOwnerHash = owner }
        guard entry != before else { return false }
        registry.accounts[id] = entry
        return true
    }

    @discardableResult
    static func recordActiveSwitch(accountId rawId: String, at now: Int, in registry: inout CodexAccountRegistry) -> Bool {
        guard let id = CodexAuthSwitcher.normalizedId(rawId) else { return false }
        var changed = false
        if registry.accounts[id] == nil {
            registry.accounts[id] = CodexAccountEntry(number: nextNumber(in: registry))
            changed = true
        }
        if registry.activeAccountId != id {
            registry.activeAccountId = id
            changed = true
        }
        if registry.timeline.last?.accountId != id {
            registry.timeline.append(CodexAccountSwitch(t: now, accountId: id))
            changed = true
        }
        return changed
    }

    static func recordActiveSwitch(accountId rawId: String, at now: Int = Int(Date().timeIntervalSince1970)) {
        mutate { registry in
            recordActiveSwitch(accountId: rawId, at: now, in: &registry)
        }
    }

    @discardableResult
    static func swapNumbers(_ a: String, _ b: String, in registry: inout CodexAccountRegistry) -> Bool {
        let ka = a.lowercased()
        let kb = b.lowercased()
        guard ka != kb, var x = registry.accounts[ka], var y = registry.accounts[kb] else { return false }
        (x.number, y.number) = (y.number, x.number)
        registry.accounts[ka] = x
        registry.accounts[kb] = y
        return true
    }

    @discardableResult
    static func removeAccount(_ rawId: String, in registry: inout CodexAccountRegistry) -> Bool {
        let id = rawId.lowercased()
        guard registry.accounts.removeValue(forKey: id) != nil else { return false }
        if registry.activeAccountId == id {
            registry.activeAccountId = nil
        }
        // 重排剩余编号保持 1, 2, ... 连续
        let ordered = registry.accounts.sorted { ($0.value.number, $0.key) < ($1.value.number, $1.key) }
        for (idx, item) in ordered.enumerated() {
            var entry = item.value
            entry.number = idx + 1
            registry.accounts[item.key] = entry
        }
        return true
    }

    @discardableResult
    static func applyObservation(
        accountId rawId: String,
        dict: [String: Any],
        isActive: Bool,
        now: Int,
        in registry: inout CodexAccountRegistry
    ) -> Bool {
        guard let id = CodexAuthSwitcher.normalizedId(rawId) else { return false }
        let before = registry
        var entry = registry.accounts[id] ?? CodexAccountEntry(number: nextNumber(in: registry))

        let acctDict = dict["account"] as? [String: Any]
        if let email = trimmedNonEmpty((dict["email"] as? String) ?? (acctDict?["email"] as? String)) {
            entry.email = email
        }
        if let plan = trimmedNonEmpty(dict["plan"] as? String) {
            entry.plan = plan
        }
        if let until = intValue(dict["subscription_until"]) ?? intValue(acctDict?["subscription_until"]), until > 0 {
            entry.subscriptionUntil = until
        }

        let updated = intValue(dict["q_updated"])
        let shouldTakeQuota: Bool = {
            if let updated, let prev = entry.qUpdated { return updated >= prev }
            if updated != nil { return true }
            return entry.p5 == nil && entry.pw == nil
        }()
        if shouldTakeQuota {
            if let p5 = doubleValue(dict["p5"]) { entry.p5 = p5 }
            if let r5 = intValue(dict["r5"]) { entry.r5 = r5 }
            if let s5 = dict["p5_stale"] as? Bool { entry.p5Stale = s5 }
            if let pw = doubleValue(dict["pw"]) { entry.pw = pw }
            if let rw = intValue(dict["rw"]) { entry.rw = rw }
            if let sw = dict["pw_stale"] as? Bool { entry.pwStale = sw }
            if let updated { entry.qUpdated = updated }
        }

        if let cards = decodeResetCards(dict["reset_cards"]) {
            entry.resetCards = cards
        } else if dict["reset_cards"] is NSNull {
            entry.resetCards = nil
        }

        if let expired = dict["auth_expired"] as? Bool {
            entry.loginExpired = expired
        } else if isActive,
                  updated != nil,
                  (dict["p5"] != nil || dict["pw"] != nil) {
            entry.loginExpired = false
        }

        registry.accounts[id] = entry
        if isActive {
            _ = recordActiveSwitch(accountId: id, at: now, in: &registry)
        }
        return registry != before
    }

    // MARK: - 输出给界面

    /// 构建 `codex.accounts` 数组；不足两个账号返回 nil（界面保持单账号干净形态）。
    static func payload(from registry: CodexAccountRegistry) -> [[String: Any]]? {
        guard registry.accounts.count >= 2 else { return nil }
        let ordered = registry.accounts.sorted { ($0.value.number, $0.key) < ($1.value.number, $1.key) }
        let activeId = registry.activeAccountId?.lowercased()
        return ordered.map { id, entry in
            var item: [String: Any] = [
                "account_id": id,
                "number": entry.number,
                "live": activeId == id,
            ]
            if let email = entry.email, !email.isEmpty { item["email"] = email }
            if let plan = entry.plan, !plan.isEmpty { item["plan"] = plan }
            if let p5 = entry.p5 { item["p5"] = p5 }
            if let r5 = entry.r5 { item["r5"] = r5 }
            if let s5 = entry.p5Stale { item["p5_stale"] = s5 }
            if let pw = entry.pw { item["pw"] = pw }
            if let rw = entry.rw { item["rw"] = rw }
            if let sw = entry.pwStale { item["pw_stale"] = sw }
            if let updated = entry.qUpdated { item["q_updated"] = updated }
            if let until = entry.subscriptionUntil, until > 0 { item["subscription_until"] = until }
            if let cards = entry.resetCards, cards.cardCount > 0 {
                var c: [String: Any] = ["count": cards.cardCount, "expires": cards.expiryTimes]
                if let u = cards.updatedEpoch { c["updated"] = u }
                item["reset_cards"] = c
            }
            if entry.loginExpired == true { item["auth_expired"] = true }
            return item
        }
    }

    /// 吸收采集器输出的活跃号 + `vault_accounts` + 切片库元数据，并挂上 `raw["codex"]["accounts"]`。
    static func attach(
        to raw: inout [String: Any],
        slices: [String: CodexAuthSliceMeta] = CodexAuthSwitcher.listSlices(),
        activeAccountId overrideActiveId: String? = nil,
        allowAuthFallback: Bool = true,
        now: Int = Int(Date().timeIntervalSince1970)
    ) {
        guard var codex = raw["codex"] as? [String: Any] else { return }
        let vaultList = codex.removeValue(forKey: "vault_accounts") as? [[String: Any]] ?? []
        let acctDict = codex["account"] as? [String: Any]
        if CodexAuthSwitcher.thirdPartyModelProvider() != nil && acctDict == nil {
            codex.removeValue(forKey: "accounts")
            raw["codex"] = codex
            return
        }
        let hasMultiAccountContext = !slices.isEmpty || !vaultList.isEmpty
        let activeId: String? = CodexAuthSwitcher.normalizedId(overrideActiveId)
            ?? CodexAuthSwitcher.normalizedId(acctDict?["account_id"] as? String)
            ?? ((allowAuthFallback && hasMultiAccountContext) ? CodexAuthSwitcher.inspectCurrentAuth()?.accountId : nil)

        mutate { registry in
            var changed = false
            // 先吸收切片库里已录入账号的基础信息（含 rendererOwnerHash）
            for (id, meta) in slices {
                if ensureEntry(
                    accountId: id,
                    email: meta.email,
                    plan: meta.plan,
                    rendererOwnerHash: meta.rendererOwnerHash,
                    in: &registry
                ) {
                    changed = true
                }
            }
            // 再吸收活跃账号
            if let activeId {
                if applyObservation(accountId: activeId, dict: codex, isActive: true, now: now, in: &registry) {
                    changed = true
                }
            }
            // 再吸收切片仓里非活跃账号的后台实时读数
            for row in vaultList {
                guard let id = CodexAuthSwitcher.normalizedId(row["account_id"] as? String),
                      id != activeId else { continue }
                if applyObservation(accountId: id, dict: row, isActive: false, now: now, in: &registry) {
                    changed = true
                }
            }
            return changed
        }

        let registry = load()
        if let rows = payload(from: registry) {
            codex["accounts"] = rows
        } else {
            codex.removeValue(forKey: "accounts")
        }
        raw["codex"] = codex
    }

    // MARK: - 内部辅助

    private static func nextNumber(in registry: CodexAccountRegistry) -> Int {
        (registry.accounts.values.map(\.number).max() ?? 0) + 1
    }

    private static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    private static func doubleValue(_ any: Any?) -> Double? {
        (any as? NSNumber)?.doubleValue
    }

    private static func intValue(_ any: Any?) -> Int? {
        (any as? NSNumber)?.intValue
    }

    private static func decodeResetCards(_ any: Any?) -> CodexResetCardSet? {
        guard let dict = any as? [String: Any],
              let count = intValue(dict["count"]),
              count > 0
        else { return nil }
        let expires = (dict["expires"] as? [Any])?.compactMap(intValue) ?? []
        return CodexResetCardSet(
            cardCount: count,
            expiryTimes: expires,
            updatedEpoch: intValue(dict["updated"])
        )
    }
}
