import Foundation
import SQLite3

@main
struct CodexResumeAutomationCheck {
    static func fail(_ message: String) -> Never {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fail(message)
        }
    }

    static func execSQL(_ dbURL: URL, _ sql: String) {
        try? FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        guard sqlite3_open(dbURL.path, &db) == SQLITE_OK, let db else {
            fail("cannot open sqlite \(dbURL.path)")
        }
        defer { sqlite3_close(db) }
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "unknown sqlite error"
            sqlite3_free(errMsg)
            fail("sqlite exec failed: \(msg)")
        }
    }

    static func main() throws {
        // 1. RRULE build & parse
        let rrule = CodexResumeAutomation.buildRRule(hour: 1, minute: 6)
        expect(rrule == "FREQ=DAILY;BYHOUR=1;BYMINUTE=6;BYSECOND=0;COUNT=1", "unexpected rrule: \(rrule)")
        let parsed = CodexResumeAutomation.parseRRuleTime(rrule)
        expect(parsed?.hour == 1 && parsed?.minute == 6 && parsed?.isOneShot == true, "parseRRuleTime failed")
        expect(CodexResumeAutomation.parseRRuleTime("FREQ=DAILY;BYHOUR=9;BYMINUTE=30")?.isOneShot == false, "recurring rule should not be one-shot")
        expect(CodexResumeAutomation.parseRRuleTime("FREQ=DAILY;BYHOUR=25;BYMINUTE=0") == nil, "invalid hour should return nil")

        // 2. recommendedTime boundaries (:00, :47, :59, past, midnight)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        func epoch(h: Int, m: Int, s: Int) -> Int {
            let comps = DateComponents(year: 2026, month: 12, day: 28, hour: h, minute: m, second: s)
            return Int(cal.date(from: comps)!.timeIntervalSince1970)
        }
        let now = epoch(h: 0, m: 30, s: 0)
        expect(CodexResumeAutomation.recommendedTime(resetEpoch: epoch(h: 1, m: 5, s: 47), now: now, calendar: cal) == CodexResumeTime(hour: 1, minute: 6), "01:05:47 -> 01:06")
        expect(CodexResumeAutomation.recommendedTime(resetEpoch: epoch(h: 1, m: 5, s: 0), now: now, calendar: cal) == CodexResumeTime(hour: 1, minute: 6), "01:05:00 -> 01:06")
        expect(CodexResumeAutomation.recommendedTime(resetEpoch: epoch(h: 1, m: 5, s: 59), now: now, calendar: cal) == CodexResumeTime(hour: 1, minute: 6), "01:05:59 -> 01:06")
        expect(CodexResumeAutomation.recommendedTime(resetEpoch: epoch(h: 23, m: 59, s: 30), now: now, calendar: cal) == CodexResumeTime(hour: 0, minute: 0), "23:59:30 -> 00:00")
        expect(CodexResumeAutomation.recommendedTime(resetEpoch: epoch(h: 0, m: 29, s: 59), now: now, calendar: cal) == nil, "past reset should return nil")

        // 3. Invalid IDs blocked
        for bad in ["", ".", "..", "../evil", "a/b", "a\\b"] {
            expect(!CodexResumeAutomation.isValidAutomationId(bad), "bad id should be rejected: \(bad)")
            do {
                try CodexResumeAutomation.cancel(id: bad)
                fail("cancel should reject \(bad)")
            } catch CodexResumeError.invalidId {}
        }

        // Prepare temporary CODEX_HOME
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("codex-resume-check-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempHome) }

        // 4. schedule escaping + dedup per targetThreadId
        let specialMsg = "继续 \"任务\"\n路径 C:\\tmp\\a\t完成"
        let first = try CodexResumeAutomation.schedule(
            threadId: "thread-aaa",
            threadTitle: "测试标题 \"带引号\"\n换行",
            hour: 1,
            minute: 6,
            message: specialMsg,
            codexHome: tempHome,
            nowMs: 1_000_000
        )
        expect(first.isManagedByTokenGlass, "scheduled id should be managed")
        let tomlURL = tempHome.appendingPathComponent("automations/\(first.id)/automation.toml")
        expect(fm.fileExists(atPath: tomlURL.path), "automation.toml should exist")

        let second = try CodexResumeAutomation.schedule(
            threadId: "thread-aaa",
            threadTitle: "测试标题更新",
            hour: 2,
            minute: 14,
            message: "继续任务",
            codexHome: tempHome,
            nowMs: 1_005_000
        )
        expect(second.id == first.id, "scheduling same thread should update in place")
        expect(second.createdAtMs == 1_000_000 && second.updatedAtMs == 1_005_000, "timestamps should preserve createdAt")

        let listedAfterDup = CodexResumeAutomation.listActiveTasks(codexHome: tempHome)
        expect(listedAfterDup.count == 1 && listedAfterDup[0].hour == 2 && listedAfterDup[0].minute == 14, "expected 1 updated task")

        // 5. Escaped message round-trip
        let escapedTask = try CodexResumeAutomation.schedule(
            threadId: "thread-esc",
            threadTitle: "转义测试",
            hour: 3,
            minute: 15,
            message: specialMsg,
            codexHome: tempHome,
            nowMs: 1_010_000
        )
        let fetchedEsc = CodexResumeAutomation.listActiveTasks(codexHome: tempHome).first { $0.id == escapedTask.id }
        expect(fetchedEsc?.prompt == specialMsg, "prompt round-trip mismatch: \(String(describing: fetchedEsc?.prompt))")

        // 6. External task updateTime preserves extra fields (model_prompt_sha256)
        let extDir = tempHome.appendingPathComponent("automations/ext-one", isDirectory: true)
        try fm.createDirectory(at: extDir, withIntermediateDirectories: true)
        let extToml = """
        version = 1
        id = "ext-one"
        kind = "heartbeat"
        name = "外部任务"
        prompt = "原始内容"
        model_prompt_sha256 = "abc123def"
        status = "ACTIVE"
        rrule = "FREQ=DAILY;BYHOUR=4;BYMINUTE=0;BYSECOND=0;COUNT=1"
        target_thread_id = "thread-ext"
        created_at = 900000
        updated_at = 900000
        """
        try extToml.write(to: extDir.appendingPathComponent("automation.toml"), atomically: true, encoding: .utf8)

        let updatedExt = try CodexResumeAutomation.updateTime(
            id: "ext-one",
            hour: 5,
            minute: 20,
            codexHome: tempHome,
            nowMs: 2_000_000
        )
        expect(updatedExt.hour == 5 && updatedExt.minute == 20, "updateTime should update hour/minute")
        let extRaw = try String(contentsOf: extDir.appendingPathComponent("automation.toml"), encoding: .utf8)
        expect(extRaw.contains("model_prompt_sha256 = \"abc123def\""), "updateTime must preserve extra fields")
        expect(extRaw.contains("prompt = \"原始内容\""), "updateTime must preserve prompt")
        expect(extRaw.contains("created_at = 900000"), "updateTime must preserve created_at")
        expect(extRaw.contains("updated_at = 2000000"), "updateTime must update updated_at")

        // 7. Filtering: PAUSED and non-heartbeat and codex.db completed state
        let pausedDir = tempHome.appendingPathComponent("automations/ext-paused", isDirectory: true)
        try fm.createDirectory(at: pausedDir, withIntermediateDirectories: true)
        try """
        version = 1
        id = "ext-paused"
        kind = "heartbeat"
        name = "已暂停"
        prompt = "x"
        status = "PAUSED"
        rrule = "FREQ=DAILY;BYHOUR=6;BYMINUTE=0;BYSECOND=0;COUNT=1"
        target_thread_id = "thread-p"
        created_at = 1
        updated_at = 1
        """.write(to: pausedDir.appendingPathComponent("automation.toml"), atomically: true, encoding: .utf8)

        let cronDir = tempHome.appendingPathComponent("automations/ext-cron", isDirectory: true)
        try fm.createDirectory(at: cronDir, withIntermediateDirectories: true)
        try """
        version = 1
        id = "ext-cron"
        kind = "cron"
        name = "独立任务"
        prompt = "x"
        status = "ACTIVE"
        rrule = "FREQ=DAILY;BYHOUR=6;BYMINUTE=0;BYSECOND=0;COUNT=1"
        target_thread_id = "thread-c"
        created_at = 1
        updated_at = 1
        """.write(to: cronDir.appendingPathComponent("automation.toml"), atomically: true, encoding: .utf8)

        // Create codex.db with local_thread_catalog + automations runtime states
        let codexDB = tempHome.appendingPathComponent("sqlite/codex.db")
        execSQL(codexDB, """
        CREATE TABLE automations (
          id TEXT PRIMARY KEY,
          status TEXT NOT NULL,
          last_run_at INTEGER,
          next_run_at INTEGER,
          updated_at INTEGER NOT NULL
        );
        INSERT INTO automations (id, status, last_run_at, next_run_at, updated_at) VALUES
          ('\(escapedTask.id)', 'ACTIVE', 1020000, NULL, 1020000),
          ('ext-one', 'ACTIVE', 1500000, NULL, 1500000);
        CREATE TABLE local_thread_catalog (
          host_id TEXT NOT NULL,
          thread_id TEXT NOT NULL,
          display_title TEXT NOT NULL,
          cwd TEXT,
          source_updated_at REAL NOT NULL,
          source_recency_at REAL NOT NULL,
          missing_candidate INTEGER NOT NULL DEFAULT 0
        );
        INSERT INTO local_thread_catalog VALUES
          ('local', 'thread-ext', '外部对话友好标题', '/Users/test/Projects/AI自媒体', 1798380000000, 1798380000000, 0),
          ('local', 'thread-old', '旧对话', '/Users/test/Projects/Demo', 1798370000, 1798370000, 0),
          ('local', 'thread-miss', '已消失', '/Users/test/Projects/X', 1798390000000, 1798390000000, 1);
        """)

        let filtered = CodexResumeAutomation.listActiveTasks(codexHome: tempHome)
        // escapedTask should be hidden (db.updated_at >= toml.updated_at && last_run_at != NULL && next_run_at IS NULL)
        // ext-one should remain (toml.updated_at 2_000_000 > db.updated_at 1_500_000)
        expect(!filtered.contains { $0.id == escapedTask.id }, "completed one-shot task should be filtered out")
        let extLoaded = filtered.first { $0.id == "ext-one" }
        expect(extLoaded?.threadTitle == "外部对话友好标题", "expected catalog title lookup, got \(String(describing: extLoaded?.threadTitle))")
        expect(!filtered.contains { $0.id == "ext-paused" }, "paused task should be filtered")
        expect(!filtered.contains { $0.id == "ext-cron" }, "cron task should be filtered")

        let catalogThreads = CodexResumeAutomation.listRecentThreads(codexHome: tempHome, limit: 8)
        expect(catalogThreads.count == 2, "expected 2 catalog threads, got \(catalogThreads.count)")
        expect(catalogThreads[0].id == "thread-ext" && catalogThreads[0].projectName == "AI自媒体", "first thread mismatch")

        // 8. Fallback to state_5.sqlite when codex.db is missing
        let fallbackHome = fm.temporaryDirectory.appendingPathComponent("codex-resume-fb-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: fallbackHome, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fallbackHome) }
        execSQL(fallbackHome.appendingPathComponent("state_5.sqlite"), """
        CREATE TABLE threads (
          id TEXT PRIMARY KEY,
          title TEXT NOT NULL,
          cwd TEXT,
          updated_at INTEGER NOT NULL,
          archived INTEGER NOT NULL DEFAULT 0
        );
        INSERT INTO threads VALUES
          ('fb-1', '回退对话', '/Users/test/App', 1798380000, 0),
          ('fb-2', '归档对话', '/Users/test/App', 1798390000, 1);
        """)
        let fbThreads = CodexResumeAutomation.listRecentThreads(codexHome: fallbackHome, limit: 5)
        expect(fbThreads.count == 1 && fbThreads[0].id == "fb-1" && fbThreads[0].projectName == "App", "fallback state_5 failed")

        // 9. cancel deletes directory and is idempotent
        try CodexResumeAutomation.cancel(id: first.id, codexHome: tempHome)
        expect(!fm.fileExists(atPath: tomlURL.path), "cancelled task should be deleted")
        try CodexResumeAutomation.cancel(id: first.id, codexHome: tempHome)

        print("codex resume automation checks passed")
    }
}
