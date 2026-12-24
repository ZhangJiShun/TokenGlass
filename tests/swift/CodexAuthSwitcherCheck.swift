import Foundation
import SQLite3

private func expect(_ cond: @autoclosure () -> Bool, _ msg: String) {
    if !cond() {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

private func makeJWT(payload: [String: Any]) -> String {
    let header = Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8)
    let body = try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    func b64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    return "\(b64url(header)).\(b64url(body)).sig"
}

private func makeAuthJSON(
    accountId: String,
    userId: String,
    email: String,
    plan: String = "plus",
    ownerId: String = "owner-xyz",
    refreshToken: String = "rt-123"
) -> Data {
    let idTok = makeJWT(payload: [
        "email": email,
        "sub": userId,
        "https://api.openai.com/auth": [
            "chatgpt_account_id": accountId,
            "chatgpt_user_id": userId,
            "chatgpt_plan_type": plan,
            "chatgpt_subscription_active_until": "2027-02-01T00:00:00Z",
        ],
    ])
    let accessTok = makeJWT(payload: [
        "exp": 2_000_000_000,
        "https://api.openai.com/auth": [
            "chatgpt_account_id": accountId,
            "chatgpt_user_id": userId,
            "chatgpt_plan_type": plan,
        ],
    ])
    let root: [String: Any] = [
        "auth_mode": "chatgpt",
        "OPENAI_API_KEY": NSNull(),
        "tokens": [
            "id_token": idTok,
            "access_token": accessTok,
            "refresh_token": refreshToken,
            "account_id": accountId,
            "login_owner_id": ownerId,
            "oauth_provenance": [
                "issuer": "https://auth.openai.com",
                "client_id": "app_EMoamEEZ73f0CkXaXp7hrann",
            ],
        ],
        "last_refresh": "2026-12-23T07:20:13Z",
    ]
    return try! JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
}

private func posixMode(_ url: URL) -> Int {
    let attrs = try! FileManager.default.attributesOfItem(atPath: url.path)
    return (attrs[.posixPermissions] as! NSNumber).intValue & 0o777
}

private func setupSQLite(_ url: URL, version: Int = 1) -> OpaquePointer {
    var db: OpaquePointer?
    expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, "open sqlite")
    let ptr = db!
    let ddl = """
    PRAGMA user_version = \(version);
    CREATE TABLE settings (
        scope TEXT NOT NULL,
        key TEXT NOT NULL,
        value TEXT NOT NULL,
        PRIMARY KEY (scope, key)
    ) WITHOUT ROWID;
    """
    expect(sqlite3_exec(ptr, ddl, nil, nil, nil) == SQLITE_OK, "create settings table")
    return ptr
}

private func putSetting(_ db: OpaquePointer, scope: String, key: String, value: String) {
    var stmt: OpaquePointer?
    let sql = "INSERT OR REPLACE INTO settings (scope, key, value) VALUES (?1, ?2, ?3)"
    expect(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, "prepare insert")
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, scope, -1, transient)
    sqlite3_bind_text(stmt, 2, key, -1, transient)
    sqlite3_bind_text(stmt, 3, value, -1, transient)
    expect(sqlite3_step(stmt) == SQLITE_DONE, "step insert")
    sqlite3_finalize(stmt)
}

private func getSetting(_ db: OpaquePointer, scope: String, key: String) -> String? {
    var stmt: OpaquePointer?
    let sql = "SELECT value FROM settings WHERE scope = ?1 AND key = ?2"
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
    defer { sqlite3_finalize(stmt) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, scope, -1, transient)
    sqlite3_bind_text(stmt, 2, key, -1, transient)
    guard sqlite3_step(stmt) == SQLITE_ROW, let c = sqlite3_column_text(stmt, 0) else { return nil }
    return String(cString: c)
}

@main
enum CodexAuthSwitcherCheck {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tokei-codex-switch-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let codexHome = root.appendingPathComponent("codex-home", isDirectory: true)
        let vaultDir = root.appendingPathComponent("vault", isDirectory: true)
        let backupsDir = root.appendingPathComponent("backups", isDirectory: true)
        let lockFile = root.appendingPathComponent("codex-auth.lock")
        try fm.createDirectory(at: codexHome, withIntermediateDirectories: true)

        let acctA = "11111111-1111-1111-1111-111111111111"
        let acctB = "22222222-2222-2222-2222-222222222222"
        let ownerA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let ownerB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

        // 1. Safe account ID checks
        expect(CodexAuthSwitcher.isSafeAccountId(acctA), "valid uuid accepted")
        expect(!CodexAuthSwitcher.isSafeAccountId("../evil"), "path traversal rejected")
        expect(!CodexAuthSwitcher.isSafeAccountId(""), "empty rejected")

        // 2. config.toml guards
        let cfgURL = codexHome.appendingPathComponent("config.toml")
        try Data("cli_auth_credentials_store = \"keyring\"\n".utf8).write(to: cfgURL)
        expect(CodexAuthSwitcher.usesKeyringAuthStore(codexHome: codexHome), "detects keyring mode")
        try Data("model_provider = \"relay\"\n[other]\ncli_auth_credentials_store = \"keyring\"\n".utf8).write(to: cfgURL)
        expect(!CodexAuthSwitcher.usesKeyringAuthStore(codexHome: codexHome), "ignores section keyring")
        expect(CodexAuthSwitcher.thirdPartyModelProvider(codexHome: codexHome) == "relay", "detects third-party provider")
        try Data("model_provider = \"openai\"\n".utf8).write(to: cfgURL)
        expect(CodexAuthSwitcher.thirdPartyModelProvider(codexHome: codexHome) == nil, "openai is not third-party")

        // 3. Save account A & verify full raw metadata + 0600 perms
        let authURL = codexHome.appendingPathComponent("auth.json")
        let dataA = makeAuthJSON(accountId: acctA, userId: "user-a", email: "a@example.com", ownerId: "owner-aaa", refreshToken: "rt-aaa")
        try dataA.write(to: authURL)

        let metaA = try CodexAuthSwitcher.withAuthLock(lockFile: lockFile) {
            try CodexAuthSwitcher.saveCurrent(codexHome: codexHome, vaultDir: vaultDir, rendererOwnerHash: ownerA, now: 1_700_000_000)
        }
        expect(metaA.accountId == acctA, "metaA accountId")
        expect(metaA.email == "a@example.com", "metaA email")
        expect(metaA.rendererOwnerHash == ownerA, "metaA ownerHash")

        let sliceAuthA = vaultDir.appendingPathComponent(acctA).appendingPathComponent("auth.json")
        expect(posixMode(sliceAuthA) == 0o600, "slice auth.json must be 0600")
        let savedObjA = try JSONSerialization.jsonObject(with: Data(contentsOf: sliceAuthA)) as! [String: Any]
        expect(savedObjA["auth_mode"] as? String == "chatgpt", "auth_mode preserved")
        let tokensA = savedObjA["tokens"] as! [String: Any]
        expect(tokensA["login_owner_id"] as? String == "owner-aaa", "login_owner_id preserved")
        expect((tokensA["oauth_provenance"] as? [String: Any])?["client_id"] as? String == "app_EMoamEEZ73f0CkXaXp7hrann", "oauth_provenance preserved")

        // 4. prepareCapture backs up + preserves A + removes live auth.json
        let prep = try CodexAuthSwitcher.prepareCapture(codexHome: codexHome, vaultDir: vaultDir, backupsDir: backupsDir, now: 1_700_000_100)
        expect(prep.savedAccountId == acctA, "prepareCapture saved current A")
        expect(!fm.fileExists(atPath: authURL.path), "prepareCapture cleared live auth.json")
        expect(fm.fileExists(atPath: prep.backupURL.appendingPathComponent("auth.json").path), "backup auth.json created")

        // 5. Save account B (capture second account) and verify restore + rollback
        let dataB = makeAuthJSON(accountId: acctB, userId: "user-b", email: "b@example.com", ownerId: "owner-bbb", refreshToken: "rt-bbb")
        try dataB.write(to: authURL)
        _ = try CodexAuthSwitcher.saveCurrent(codexHome: codexHome, vaultDir: vaultDir, rendererOwnerHash: ownerB, now: 1_700_000_200)
        expect(CodexAuthSwitcher.listSlices(vaultDir: vaultDir).count == 2, "two slices listed")

        try CodexAuthSwitcher.restore(accountId: acctA, codexHome: codexHome, vaultDir: vaultDir)
        expect(CodexAuthSwitcher.inspectCurrentAuth(codexHome: codexHome)?.accountId == acctA, "restored A")
        expect(posixMode(authURL) == 0o600, "restored live auth.json is 0600")

        // Corrupted slice rejected
        let corruptDir = vaultDir.appendingPathComponent("33333333-3333-3333-3333-333333333333", isDirectory: true)
        try fm.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: corruptDir.appendingPathComponent("auth.json"))
        var threwCorrupt = false
        do {
            try CodexAuthSwitcher.restore(accountId: "33333333-3333-3333-3333-333333333333", codexHome: codexHome, vaultDir: vaultDir)
        } catch CodexSwitchError.sliceCorrupted {
            threwCorrupt = true
        }
        expect(threwCorrupt, "corrupted slice rejected")

        // Backup pruning keeps at most keep=2
        for i in 0..<4 {
            _ = try CodexAuthSwitcher.backup(codexHome: codexHome, backupsDir: backupsDir, now: 1_700_001_000 + i, keep: 2)
        }
        let bkDirs = try fm.contentsOfDirectory(atPath: backupsDir.path).filter { $0.hasPrefix("backup-") }
        expect(bkDirs.count == 2, "backup pruning keeps latest 2")

        // Rollback restores A
        let bkA = try CodexAuthSwitcher.backup(codexHome: codexHome, backupsDir: backupsDir, now: 1_700_002_000)
        try CodexAuthSwitcher.restore(accountId: acctB, codexHome: codexHome, vaultDir: vaultDir)
        expect(CodexAuthSwitcher.inspectCurrentAuth(codexHome: codexHome)?.accountId == acctB, "switched to B")
        try CodexAuthSwitcher.rollback(from: bkA, codexHome: codexHome)
        expect(CodexAuthSwitcher.inspectCurrentAuth(codexHome: codexHome)?.accountId == acctA, "rolled back to A")

        // Remove slice
        try CodexAuthSwitcher.removeSlice(accountId: acctB, vaultDir: vaultDir)
        expect(CodexAuthSwitcher.listSlices(vaultDir: vaultDir)[acctB] == nil, "removed slice B")

        // 6. CodexDesktopStateBridge tests
        let dbURL = codexHome.appendingPathComponent(CodexDesktopStateBridge.sqliteFilename)
        let db = setupSQLite(dbURL, version: 1)
        putSetting(db, scope: "global", key: "electron-renderer-content-owner", value: "\"\(ownerA)\"")
        putSetting(db, scope: "global", key: "electron-owner-value:local-projects:\(ownerA)", value: #"{"p1":{"name":"Project1"}}"#)
        putSetting(db, scope: "global", key: "electron-owner-value:local-projects:\(ownerB)", value: #"{"p2":{"name":"Project2"}}"#)
        putSetting(db, scope: "global", key: "electron-owner-value:project-order:\(ownerA)", value: #"["p1","p2"]"#)
        putSetting(db, scope: "global", key: "electron-owner-value:project-order:\(ownerB)", value: #"["p2"]"#)
        putSetting(db, scope: "electron-owner-atoms:\(ownerA)", key: "dummy-atom", value: "{}")
        putSetting(db, scope: "electron-owner-atoms:\(ownerA)", key: "sidebar-project-expanded-v1-codex:p1", value: "true")
        putSetting(db, scope: "electron-owner-atoms:\(ownerA)", key: "unified-sidebar-pinned-order-v1", value: #"["pin-a"]"#)
        putSetting(db, scope: "electron-owner-atoms:\(ownerB)", key: "unified-sidebar-pinned-order-v1", value: "[]")
        // Cloud keys MUST NOT be copied
        putSetting(db, scope: "electron-owner-atoms:\(ownerA)", key: "chatgpt-sidebar-state-v1", value: #"{"secret":"cloud"}"#)
        putSetting(db, scope: "electron-owner-atoms:\(ownerA)", key: "cloud-aeon-sidebar-cache-v1", value: #"{"cloud":1}"#)
        sqlite3_close(db)

        expect(CodexDesktopStateBridge.readRendererOwnerHash(codexHome: codexHome) == ownerA, "read renderer owner hash")

        let bridgeBk = root.appendingPathComponent("bridge-bk", isDirectory: true)
        let outcome = try CodexDesktopStateBridge.bridgeLocalState(codexHome: codexHome, fromOwner: ownerA, toOwner: ownerB, backupDir: bridgeBk)
        if case .bridged(let count) = outcome {
            expect(count >= 3, "expected at least 3 bridged keys, got \(count)")
        } else {
            expect(false, "expected bridged outcome, got \(outcome)")
        }

        var checkDB: OpaquePointer?
        expect(sqlite3_open_v2(dbURL.path, &checkDB, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, "reopen sqlite")
        let projectsB = getSetting(checkDB!, scope: "global", key: "electron-owner-value:local-projects:\(ownerB)")!
        expect(projectsB.contains("p1") && projectsB.contains("p2"), "merged local-projects preserves both p1 and p2")
        let orderB = getSetting(checkDB!, scope: "global", key: "electron-owner-value:project-order:\(ownerB)")!
        expect(orderB == #"["p1","p2"]"#, "project-order follows donor without dupes: \(orderB)")
        expect(getSetting(checkDB!, scope: "electron-owner-atoms:\(ownerB)", key: "sidebar-project-expanded-v1-codex:p1") == "true", "expanded state bridged")
        expect(getSetting(checkDB!, scope: "electron-owner-atoms:\(ownerB)", key: "unified-sidebar-pinned-order-v1") == "[]", "explicit empty pin list preserved")
        expect(getSetting(checkDB!, scope: "electron-owner-atoms:\(ownerB)", key: "chatgpt-sidebar-state-v1") == nil, "cloud sidebar NOT copied")
        expect(getSetting(checkDB!, scope: "electron-owner-atoms:\(ownerB)", key: "cloud-aeon-sidebar-cache-v1") == nil, "cloud cache NOT copied")

        // Simulate a newer edit to expanded key after bridging; rollback must NOT clobber it, but MUST revert local-projects!
        putSetting(checkDB!, scope: "electron-owner-atoms:\(ownerB)", key: "sidebar-project-expanded-v1-codex:p1", value: "false")
        sqlite3_close(checkDB!)

        try CodexDesktopStateBridge.rollbackLocalState(codexHome: codexHome, backupDir: bridgeBk)
        var afterRb: OpaquePointer?
        expect(sqlite3_open_v2(dbURL.path, &afterRb, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, "reopen after rollback")
        expect(getSetting(afterRb!, scope: "global", key: "electron-owner-value:local-projects:\(ownerB)") == #"{"p2":{"name":"Project2"}}"#, "local-projects rolled back")
        expect(getSetting(afterRb!, scope: "electron-owner-atoms:\(ownerB)", key: "sidebar-project-expanded-v1-codex:p1") == "false", "newer edit NOT clobbered by rollback")
        sqlite3_close(afterRb!)

        // Unknown schema version skipped cleanly
        let v2URL = root.appendingPathComponent("v2", isDirectory: true)
        try fm.createDirectory(at: v2URL, withIntermediateDirectories: true)
        let v2DB = setupSQLite(v2URL.appendingPathComponent(CodexDesktopStateBridge.sqliteFilename), version: 99)
        sqlite3_close(v2DB)
        let skip = try CodexDesktopStateBridge.bridgeLocalState(codexHome: v2URL, fromOwner: ownerA, toOwner: ownerB, backupDir: bridgeBk)
        expect(skip == .skipped(reason: "unsupported schema version"), "unknown schema version skipped")

        print("codex auth switcher checks passed")
    }
}
