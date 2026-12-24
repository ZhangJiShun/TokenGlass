import Foundation
import SQLite3

public enum CodexStateBridgeOutcome: Equatable, Sendable {
    case bridged(keysUpdated: Int)
    case skipped(reason: String)
}

/// 桥接 Codex Desktop 26.11+ 按账号隔离的 `.codex-global-state.sqlite` 本地项目/工作区/侧边栏状态。
/// - 仅同步白名单内的「本地」键，绝不搬运云端项目、云端对话或远程主机偏好；
/// - 仅在 `com.openai.codex` 桌面端完全退出后调用；
/// - 写库前把精确的 `(scope, key, previousValue, writtenValue)` 落盘供字段级无损回滚。
public enum CodexDesktopStateBridge {
    public static let sqliteFilename = ".codex-global-state.sqlite"
    public static let rollbackFilename = "global-state-rollback.json"
    private static let globalScope = "global"
    private static let ownerKey = "electron-renderer-content-owner"
    private static let ownerValuePrefix = "electron-owner-value:"
    private static let ownerAtomsPrefix = "electron-owner-atoms:"
    private static let expandedProjectPrefix = "sidebar-project-expanded-v1-codex:"

    /// `global` scope 下 `electron-owner-value:<subkey>:<owner>` 的本地白名单。
    public static let localOwnerValueSubkeys: [String] = [
        "open-in-target-preferences",
        "worktree-repository-preferences",
        "active-workspace-roots",
        "electron-saved-workspace-roots",
        "electron-workspace-root-labels",
        "local-projects",
        "app-server-project-id-by-legacy-project-id-by-host",
        "app-server-projects-migration-by-host",
        "app-server-pending-project-deletions-by-host",
        "selected-project",
        "project-writable-roots",
        "project-appearances",
        "project-files",
        "pinned-thread-ids",
        "app-server-migrated-pinned-thread-ids-by-host",
        "pinned-project-ids",
        "sidebar-project-thread-orders",
        "sidebar-thread-metadata",
        "thread-project-assignments",
        "thread-project-membership-host-ids",
        "thread-writable-roots",
        "thread-workspace-root-hints",
        "thread-projectless-output-directories",
        "projectless-thread-ids",
        "project-order",
    ]

    /// `electron-owner-atoms:<owner>` scope 下的本地界面布局与引导白名单。
    public static let sharedLocalAtomKeys: [String] = [
        "last_completed_onboarding",
        "electron:onboarding-projectless-completed",
        "electron:bedrock-govcloud-guidance-acknowledged",
        "ctrl-tab-shortcut-notice-shown",
        "number-shortcut-notice-shown",
        "thread-sort-key",
        "unified-sidebar-project-order-v1",
        "app-server-pinned-thread-order-v1",
        "unified-sidebar-pinned-order-v1",
    ]

    /// 优先跟随切出账号当前排列/展开的键（但仍保留目标账号独有的额外项）。
    private static let donorPreferredValueSubkeys: Set<String> = [
        "active-workspace-roots",
        "electron-saved-workspace-roots",
        "project-order",
        "selected-project",
    ]

    /// 仅当目标账号尚未设置时才从切出账号补种（尊重用户主动清空的置顶列表）。
    private static let seedOnlyAtomKeys: Set<String> = [
        "app-server-pinned-thread-order-v1",
        "unified-sidebar-pinned-order-v1",
    ]

    private struct RollbackRow: Codable {
        var scope: String
        var key: String
        var previousValue: String?
        var writtenValue: String
    }

    // MARK: - 公开接口

    public static func readRendererOwnerHash(codexHome: URL = TokeiPaths.codexHomeDir()) -> String? {
        let dbURL = codexHome.appendingPathComponent(sqliteFilename)
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 300)
        guard userVersion(db) == 1 else { return nil }
        guard let raw = queryValue(db, scope: globalScope, key: ownerKey) else { return nil }
        let owner = decodeJSONStringOrTrim(raw)
        return isValidOwnerHash(owner) ? owner : nil
    }

    @discardableResult
    public static func bridgeLocalState(
        codexHome: URL = TokeiPaths.codexHomeDir(),
        fromOwner: String,
        toOwner: String,
        backupDir: URL
    ) throws -> CodexStateBridgeOutcome {
        guard isValidOwnerHash(fromOwner), isValidOwnerHash(toOwner) else {
            return .skipped(reason: "invalid owner hash")
        }
        guard fromOwner != toOwner else {
            return .skipped(reason: "same owner")
        }
        let dbURL = codexHome.appendingPathComponent(sqliteFilename)
        guard FileManager.default.fileExists(atPath: dbURL.path) else {
            return .skipped(reason: "global state database missing")
        }

        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let db { sqlite3_close(db) }
            throw CodexSwitchError.ioFailed(msg)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)

        guard let version = userVersion(db), version == 1 else {
            return .skipped(reason: "unsupported schema version")
        }

        try exec(db, "BEGIN IMMEDIATE")
        var committed = false
        defer {
            if !committed {
                _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            }
        }

        var updates: [RollbackRow] = []

        // 1. global scope 下的 electron-owner-value:<subkey>:<owner>
        for subkey in localOwnerValueSubkeys {
            let fromKey = "\(ownerValuePrefix)\(subkey):\(fromOwner)"
            let toKey = "\(ownerValuePrefix)\(subkey):\(toOwner)"
            guard let donorRaw = queryValue(db, scope: globalScope, key: fromKey) else { continue }
            let targetRaw = queryValue(db, scope: globalScope, key: toKey)
            let mergedRaw = mergeJSONValue(
                donorRaw: donorRaw,
                targetRaw: targetRaw,
                donorPreferred: donorPreferredValueSubkeys.contains(subkey)
            )
            if mergedRaw != targetRaw {
                updates.append(RollbackRow(
                    scope: globalScope,
                    key: toKey,
                    previousValue: targetRaw,
                    writtenValue: mergedRaw
                ))
            }
        }

        // 2. electron-owner-atoms:<owner> scope 下的本地白名单键
        let fromAtomsScope = "\(ownerAtomsPrefix)\(fromOwner)"
        let toAtomsScope = "\(ownerAtomsPrefix)\(toOwner)"
        for key in sharedLocalAtomKeys {
            guard let donorRaw = queryValue(db, scope: fromAtomsScope, key: key) else { continue }
            let targetRaw = queryValue(db, scope: toAtomsScope, key: key)
            if seedOnlyAtomKeys.contains(key), targetRaw != nil {
                continue
            }
            let mergedRaw: String
            if key == "unified-sidebar-project-order-v1" {
                mergedRaw = mergeJSONValue(donorRaw: donorRaw, targetRaw: targetRaw, donorPreferred: true)
            } else {
                mergedRaw = targetRaw ?? donorRaw
            }
            if mergedRaw != targetRaw {
                updates.append(RollbackRow(
                    scope: toAtomsScope,
                    key: key,
                    previousValue: targetRaw,
                    writtenValue: mergedRaw
                ))
            }
        }

        // 3. 本地项目展开/折叠状态（前缀 sidebar-project-expanded-v1-codex:）
        for (key, donorRaw) in queryPrefix(db, scope: fromAtomsScope, prefix: expandedProjectPrefix) {
            let targetRaw = queryValue(db, scope: toAtomsScope, key: key)
            if targetRaw != donorRaw {
                updates.append(RollbackRow(
                    scope: toAtomsScope,
                    key: key,
                    previousValue: targetRaw,
                    writtenValue: donorRaw
                ))
            }
        }

        guard !updates.isEmpty else {
            try exec(db, "COMMIT")
            committed = true
            return .bridged(keysUpdated: 0)
        }

        // 先落盘精确回滚记录，再执行写库提交
        try AtomicFileStore.ensurePrivateDirectory(backupDir)
        let rollbackURL = backupDir.appendingPathComponent(rollbackFilename)
        try AtomicFileStore.writePrivateJSON(updates, to: rollbackURL, outputFormatting: [.sortedKeys], syncDirectory: false)

        for row in updates {
            try upsert(db, scope: row.scope, key: row.key, value: row.writtenValue)
        }
        try exec(db, "COMMIT")
        committed = true
        return .bridged(keysUpdated: updates.count)
    }

    /// 精确字段级回滚：仅当当前数据库里该键仍等于本次写入值时才恢复原值，绝不覆盖后续新增数据。
    public static func rollbackLocalState(
        codexHome: URL = TokeiPaths.codexHomeDir(),
        backupDir: URL
    ) throws {
        let rollbackURL = backupDir.appendingPathComponent(rollbackFilename)
        guard FileManager.default.fileExists(atPath: rollbackURL.path) else { return }
        let data = try Data(contentsOf: rollbackURL)
        let rows = try JSONDecoder().decode([RollbackRow].self, from: data)
        guard !rows.isEmpty else { return }

        let dbURL = codexHome.appendingPathComponent(sqliteFilename)
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return }

        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let db { sqlite3_close(db) }
            throw CodexSwitchError.ioFailed(msg)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)

        try exec(db, "BEGIN IMMEDIATE")
        var committed = false
        defer {
            if !committed {
                _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            }
        }
        for row in rows {
            let current = queryValue(db, scope: row.scope, key: row.key)
            guard current == row.writtenValue else { continue }
            if let previous = row.previousValue {
                try upsert(db, scope: row.scope, key: row.key, value: previous)
            } else {
                try deleteRow(db, scope: row.scope, key: row.key)
            }
        }
        try exec(db, "COMMIT")
        committed = true
    }

    // MARK: - JSON 合并辅助

    private static func mergeJSONValue(donorRaw: String, targetRaw: String?, donorPreferred: Bool) -> String {
        guard let targetRaw else { return donorRaw }
        guard let donorData = donorRaw.data(using: .utf8),
              let targetData = targetRaw.data(using: .utf8),
              let donorObj = try? JSONSerialization.jsonObject(with: donorData, options: [.fragmentsAllowed]),
              let targetObj = try? JSONSerialization.jsonObject(with: targetData, options: [.fragmentsAllowed])
        else {
            return donorPreferred ? donorRaw : targetRaw
        }

        if let donorDict = donorObj as? [String: Any], let targetDict = targetObj as? [String: Any] {
            var merged = targetDict
            for (k, dv) in donorDict {
                if let tv = merged[k] {
                    if tv is NSNull {
                        merged[k] = dv
                    } else if let dSub = dv as? [String: Any], let tSub = tv as? [String: Any] {
                        var sub = tSub
                        for (sk, sv) in dSub where sub[sk] == nil || sub[sk] is NSNull {
                            sub[sk] = sv
                        }
                        merged[k] = sub
                    }
                } else {
                    merged[k] = dv
                }
            }
            if NSDictionary(dictionary: merged).isEqual(to: targetDict) {
                return targetRaw
            }
            if let encoded = encodeJSON(merged) { return encoded }
            return targetRaw
        }

        if let donorArr = donorObj as? [Any], let targetArr = targetObj as? [Any] {
            let primary = donorPreferred ? donorArr : targetArr
            let secondary = donorPreferred ? targetArr : donorArr
            var out: [Any] = []
            var seenStrings = Set<String>()
            func appendUnique(_ item: Any) {
                if let s = item as? String {
                    if seenStrings.insert(s).inserted { out.append(s) }
                } else if let encoded = encodeJSON(item) {
                    if seenStrings.insert("__json__:" + encoded).inserted { out.append(item) }
                } else {
                    out.append(item)
                }
            }
            for item in primary { appendUnique(item) }
            for item in secondary { appendUnique(item) }
            if NSArray(array: out).isEqual(to: targetArr) {
                return targetRaw
            }
            if let encoded = encodeJSON(out) { return encoded }
            return targetRaw
        }

        return donorPreferred ? donorRaw : targetRaw
    }

    private static func encodeJSON(_ obj: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        return text
    }

    // MARK: - SQLite 辅助

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func isValidOwnerHash(_ owner: String) -> Bool {
        guard !owner.isEmpty, owner != "signed-out", owner.count >= 16, owner.count <= 128 else {
            return false
        }
        return owner.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }
    }

    private static func decodeJSONStringOrTrim(_ raw: String) -> String {
        if let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(String.self, from: data) {
            return decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw.trimmingCharacters(in: CharacterSet(charactersIn: "\" \t\n\r"))
    }

    private static func userVersion(_ db: OpaquePointer) -> Int? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int(stmt, 0))
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "sqlite rc=\(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw CodexSwitchError.ioFailed(msg)
        }
    }

    private static func queryValue(_ db: OpaquePointer, scope: String, key: String) -> String? {
        var stmt: OpaquePointer?
        let sql = "SELECT value FROM settings WHERE scope = ?1 AND key = ?2"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, scope, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, key, -1, sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        return String(cString: cStr)
    }

    private static func queryPrefix(_ db: OpaquePointer, scope: String, prefix: String) -> [(String, String)] {
        var stmt: OpaquePointer?
        let sql = "SELECT key, value FROM settings WHERE scope = ?1 AND key LIKE ?2 ORDER BY key"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, scope, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, prefix + "%", -1, sqliteTransient)
        var out: [(String, String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let k = sqlite3_column_text(stmt, 0), let v = sqlite3_column_text(stmt, 1) {
                out.append((String(cString: k), String(cString: v)))
            }
        }
        return out
    }

    private static func upsert(_ db: OpaquePointer, scope: String, key: String, value: String) throws {
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO settings (scope, key, value) VALUES (?1, ?2, ?3)
        ON CONFLICT (scope, key) DO UPDATE SET value = excluded.value
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CodexSwitchError.ioFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, scope, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, key, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 3, value, -1, sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw CodexSwitchError.ioFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private static func deleteRow(_ db: OpaquePointer, scope: String, key: String) throws {
        var stmt: OpaquePointer?
        let sql = "DELETE FROM settings WHERE scope = ?1 AND key = ?2"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CodexSwitchError.ioFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, scope, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, key, -1, sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw CodexSwitchError.ioFailed(String(cString: sqlite3_errmsg(db)))
        }
    }
}
