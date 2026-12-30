import Foundation
import SQLite3

@main
struct CodexRelayCoreCheck {
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    static func writeJSONL(_ lines: [String], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        try data.write(to: url)
    }

    static func makeState5DB(at codexHome: URL, rows: [(id: String, path: String, updatedAt: Int)]) throws {
        let dbURL = codexHome.appendingPathComponent("state_5.sqlite")
        var db: OpaquePointer?
        expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK && db != nil, "open state_5.sqlite")
        defer { if let db { sqlite3_close(db) } }
        let createSQL = "CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0, updated_at INTEGER NOT NULL DEFAULT 0);"
        expect(sqlite3_exec(db, createSQL, nil, nil, nil) == SQLITE_OK, "create threads table")
        for row in rows {
            var stmt: OpaquePointer?
            let ins = "INSERT INTO threads (id, rollout_path, archived, updated_at) VALUES (?1, ?2, 0, ?3);"
            expect(sqlite3_prepare_v2(db, ins, -1, &stmt, nil) == SQLITE_OK, "prepare insert")
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(stmt, 1, row.id, -1, transient)
            sqlite3_bind_text(stmt, 2, row.path, -1, transient)
            sqlite3_bind_int64(stmt, 3, Int64(row.updatedAt))
            expect(sqlite3_step(stmt) == SQLITE_DONE, "insert thread row")
            sqlite3_finalize(stmt)
        }
    }

    static func main() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tg-relay-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        // 1. CodexThreadObserver: running / normal / usage limit / user aborted
        let rolloutRunning = tempRoot.appendingPathComponent("r-run.jsonl")
        try writeJSONL([
            #"{"timestamp":"2026-12-30T01:30:00.000Z","type":"event_msg","payload":{"type":"task_started"}}"#,
            #"{"timestamp":"2026-12-30T01:31:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":42.0,"resets_at":1798576877}}}}"#,
        ], to: rolloutRunning)
        let obsRun = CodexThreadObserver.observeRolloutFile(rolloutRunning)
        expect(obsRun.state == .running, "expected running state")
        expect(obsRun.latestFiveHourUsed == 42.0, "expected 42% used")
        expect(obsRun.latestFiveHourResetAt == 1798576877, "expected reset timestamp")

        let rolloutNormal = tempRoot.appendingPathComponent("r-ok.jsonl")
        try writeJSONL([
            #"{"timestamp":"2026-12-30T01:30:00Z","type":"event_msg","payload":{"type":"task_started"}}"#,
            #"{"timestamp":"2026-12-30T01:35:00Z","type":"event_msg","payload":{"type":"task_complete","error":null}}"#,
        ], to: rolloutNormal)
        let obsOk = CodexThreadObserver.observeRolloutFile(rolloutNormal)
        expect(obsOk.state == .completedNormal, "expected completedNormal")

        let rolloutLimit = tempRoot.appendingPathComponent("r-limit.jsonl")
        try writeJSONL([
            #"{"timestamp":"2026-12-30T01:30:00Z","type":"event_msg","payload":{"type":"task_started"}}"#,
            #"{"timestamp":"2026-12-30T01:39:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":100.0,"resets_at":1798580000}}}}"#,
            #"{"timestamp":"2026-12-30T01:40:00Z","type":"event_msg","payload":{"type":"task_complete","error":{"message":"You’ve hit your usage limit."}}}"#,
        ], to: rolloutLimit)
        let obsLimit = CodexThreadObserver.observeRolloutFile(rolloutLimit)
        expect(obsLimit.state == .completedUsageLimit, "expected completedUsageLimit")
        expect(obsLimit.latestFiveHourResetAt == 1798580000, "expected latest reset")

        let rolloutAbort = tempRoot.appendingPathComponent("r-abort.jsonl")
        try writeJSONL([
            #"{"timestamp":"2026-12-30T01:30:00Z","type":"event_msg","payload":{"type":"task_started"}}"#,
            #"{"timestamp":"2026-12-30T01:32:00Z","type":"event_msg","payload":{"type":"turn_aborted","reason":"interrupted"}}"#,
        ], to: rolloutAbort)
        expect(CodexThreadObserver.observeRolloutFile(rolloutAbort).state == .abortedByUser, "expected abortedByUser")

        // 2. hasOtherRunningThreads ignores stale running files and excluded thread
        let now = Int(Date().timeIntervalSince1970)
        let staleRollout = tempRoot.appendingPathComponent("r-stale.jsonl")
        try writeJSONL([#"{"timestamp":"2026-12-29T01:00:00Z","type":"event_msg","payload":{"type":"task_started"}}"#], to: staleRollout)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(now - 3600))], ofItemAtPath: staleRollout.path)
        try makeState5DB(at: tempRoot, rows: [
            (id: "t-main", path: rolloutRunning.path, updatedAt: now),
            (id: "t-stale", path: staleRollout.path, updatedAt: now - 100),
        ])
        expect(!CodexThreadObserver.hasOtherRunningThreads(excluding: "t-main", codexHome: tempRoot, now: now), "stale thread should not block")
        expect(CodexThreadObserver.hasOtherRunningThreads(excluding: "t-other", codexHome: tempRoot, now: now), "active other thread must block")

        // 3. selectNextAccount: readyNow / soonest waiting / weekly exhausted / 3 accounts
        let tNow = 1_800_000_000
        let acctA = CodexRelayAccountReading(
            accountId: "acct-a", number: 1, isSignedIn: true, hasSavedSlice: true,
            fiveHourUsed: 100, fiveHourResetAt: tNow + 7200, weekUsed: 50, weekResetAt: tNow + 86_400
        )
        let acctB = CodexRelayAccountReading(
            accountId: "acct-b", number: 2, isSignedIn: false, hasSavedSlice: true,
            fiveHourUsed: 100, fiveHourResetAt: tNow + 1800, weekUsed: 40, weekResetAt: tNow + 86_400
        )
        let pickWait = CodexRelayPlanner.selectNextAccount(participants: ["acct-a", "acct-b"], accounts: [acctA, acctB], excluding: "acct-a", now: tNow)
        if case .waitUntil(let id, let epoch) = pickWait {
            expect(id == "acct-b", "should pick soonest reset acct-b")
            expect(epoch == (((tNow + 1800) / 60) + 1) * 60, "trigger must round to next minute after reset")
        } else {
            expect(false, "expected waitUntil acct-b")
        }

        let acctC = CodexRelayAccountReading(
            accountId: "acct-c", number: 3, isSignedIn: false, hasSavedSlice: true,
            fiveHourUsed: 20, fiveHourResetAt: tNow + 5000, weekUsed: 30, weekResetAt: tNow + 86_400
        )
        expect(CodexRelayPlanner.selectNextAccount(participants: ["acct-a", "acct-b", "acct-c"], accounts: [acctA, acctB, acctC], excluding: "acct-a", now: tNow) == .readyNow(accountId: "acct-c"), "should pick readyNow acct-c")

        let acctAWeekFull = CodexRelayAccountReading(accountId: "acct-a", number: 1, isSignedIn: true, hasSavedSlice: true, fiveHourUsed: 0, fiveHourResetAt: tNow + 1000, weekUsed: 100, weekResetAt: tNow + 86_400)
        let acctBWeekFull = CodexRelayAccountReading(accountId: "acct-b", number: 2, isSignedIn: false, hasSavedSlice: true, fiveHourUsed: 0, fiveHourResetAt: tNow + 1000, weekUsed: 100, weekResetAt: tNow + 86_400)
        if case .unavailable = CodexRelayPlanner.selectNextAccount(participants: ["acct-a", "acct-b"], accounts: [acctAWeekFull, acctBWeekFull], excluding: nil, now: tNow) {
        } else {
            expect(false, "both weekly exhausted must return unavailable")
        }

        // 4. evaluateTick lifecycle transitions
        var job = CodexRelayJob(
            id: "job-1234",
            threadId: "t-main",
            threadTitle: "Test",
            prompt: "continue",
            participantAccountIds: ["acct-a", "acct-b"],
            triggerMode: .onLimitOnly,
            maxRounds: 2,
            keepAwake: true,
            phase: .scheduled,
            completedRounds: 0,
            currentAccountId: "acct-a",
            nextAccountId: "acct-a",
            nextActionAt: tNow + 300,
            roundBaselineTimestampMs: 1000,
            createdAt: tNow,
            updatedAt: tNow
        )

        // 4a. scheduled -> running on new task_started
        let decRun = CodexRelayPlanner.evaluateTick(
            job: job,
            observation: CodexThreadObservation(state: .running, lastEventTimestampMs: 2000, lastStartedTimestampMs: 2000),
            otherThreadsBusy: false, standaloneCLIBusy: false, desktopRunning: true,
            accounts: [acctA, acctB], activeAccountId: "acct-a", now: tNow
        )
        expect(decRun.job.phase == .running, "scheduled must move to running")

        // 4b. running -> normal completion under onLimitOnly stops cleanly
        let decDone = CodexRelayPlanner.evaluateTick(
            job: decRun.job,
            observation: CodexThreadObservation(state: .completedNormal, lastEventTimestampMs: 3000, lastStartedTimestampMs: 2000),
            otherThreadsBusy: false, standaloneCLIBusy: false, desktopRunning: true,
            accounts: [acctA, acctB], activeAccountId: "acct-a", now: tNow + 10
        )
        expect(decDone.job.phase == .completed, "onLimitOnly must complete on normal stop")
        expect(decDone.job.completedRounds == 1, "completedRounds should increment")

        // 4c. running -> abortedByUser stops cleanly and cancels pending automation
        let decAbort = CodexRelayPlanner.evaluateTick(
            job: decRun.job,
            observation: CodexThreadObservation(state: .abortedByUser, lastEventTimestampMs: 3000, lastStartedTimestampMs: 2000),
            otherThreadsBusy: false, standaloneCLIBusy: false, desktopRunning: true,
            accounts: [acctA, acctB], activeAccountId: "acct-a", now: tNow + 10
        )
        expect(decAbort.job.phase == .completed, "user abort must stop relay")
        expect(decAbort.effects.contains { if case .cancelAutomation = $0 { return true }; return false }, "abort must cancel automation")

        // 4d. running -> usage limit with both exhausted enters waitingQuota for soonest acct-b
        let decWait = CodexRelayPlanner.evaluateTick(
            job: decRun.job,
            observation: CodexThreadObservation(state: .completedUsageLimit, lastEventTimestampMs: 4000, lastStartedTimestampMs: 2000, latestFiveHourUsed: 100, latestFiveHourResetAt: tNow + 7200),
            otherThreadsBusy: false, standaloneCLIBusy: false, desktopRunning: true,
            accounts: [acctA, acctB], activeAccountId: "acct-a", now: tNow + 20
        )
        expect(decWait.job.phase == .waitingQuota, "both full should enter waitingQuota")
        expect(decWait.job.nextAccountId == "acct-b", "should target soonest acct-b")

        // 4e. running -> usage limit with acct-b readyNow and other thread busy enters waitingIdle, then switches when idle
        let acctBReady = CodexRelayAccountReading(accountId: "acct-b", number: 2, isSignedIn: false, hasSavedSlice: true, fiveHourUsed: 10, fiveHourResetAt: tNow + 9000, weekUsed: 30, weekResetAt: tNow + 86_400)
        let decIdle = CodexRelayPlanner.evaluateTick(
            job: decRun.job,
            observation: CodexThreadObservation(state: .completedUsageLimit, lastEventTimestampMs: 5000, lastStartedTimestampMs: 2000, latestFiveHourUsed: 100, latestFiveHourResetAt: tNow + 7200),
            otherThreadsBusy: true, standaloneCLIBusy: false, desktopRunning: true,
            accounts: [acctA, acctBReady], activeAccountId: "acct-a", now: tNow + 20
        )
        expect(decIdle.job.phase == .waitingIdle, "busy other thread must defer to waitingIdle")

        let decSwitch = CodexRelayPlanner.evaluateTick(
            job: decIdle.job,
            observation: CodexThreadObservation(state: .completedUsageLimit, lastEventTimestampMs: 5000, lastStartedTimestampMs: 2000),
            otherThreadsBusy: false, standaloneCLIBusy: false, desktopRunning: true,
            accounts: [acctA, acctBReady], activeAccountId: "acct-a", now: tNow + 30
        )
        expect(decSwitch.job.phase == .switching, "once idle must trigger switching")
        expect(decSwitch.effects.contains { if case .switchAccount(let id, _, _) = $0 { return id == "acct-b" }; return false }, "should emit switchAccount to acct-b")

        // 4f. everyTurnEnd continues after normal stop until maxRounds
        var everyJob = decRun.job
        everyJob.triggerMode = .everyTurnEnd
        let decEvery = CodexRelayPlanner.evaluateTick(
            job: everyJob,
            observation: CodexThreadObservation(state: .completedNormal, lastEventTimestampMs: 6000, lastStartedTimestampMs: 2000),
            otherThreadsBusy: false, standaloneCLIBusy: false, desktopRunning: true,
            accounts: [acctA, acctBReady], activeAccountId: "acct-a", now: tNow + 20
        )
        expect(decEvery.job.phase == .switching && decEvery.job.completedRounds == 1, "everyTurnEnd should continue to next account")

        var capJob = everyJob
        capJob.completedRounds = 1
        let decCap = CodexRelayPlanner.evaluateTick(
            job: capJob,
            observation: CodexThreadObservation(state: .completedNormal, lastEventTimestampMs: 7000, lastStartedTimestampMs: 2000),
            otherThreadsBusy: false, standaloneCLIBusy: false, desktopRunning: true,
            accounts: [acctA, acctBReady], activeAccountId: "acct-a", now: tNow + 20
        )
        expect(decCap.job.phase == .completed && decCap.job.completedRounds == 2, "must stop at maxRounds")

        // 4g. consecutive 3 missed triggers stop with error
        job.phase = .scheduled
        job.nextActionAt = tNow
        job.consecutiveFailures = 2
        let decFail = CodexRelayPlanner.evaluateTick(
            job: job,
            observation: CodexThreadObservation(state: .idle, lastEventTimestampMs: 500),
            otherThreadsBusy: false, standaloneCLIBusy: false, desktopRunning: true,
            accounts: [acctA, acctB], activeAccountId: "acct-a", now: tNow + CodexRelayPlanner.triggerGraceSeconds + 1
        )
        expect(decFail.job.phase == .stoppedError, "3 consecutive misses must stop with error")

        // 5. tg-relay-* and tg-resume-* coexist without overwriting each other
        let autoHome = tempRoot.appendingPathComponent("auto-home", isDirectory: true)
        let singleTask = try CodexResumeAutomation.schedule(
            threadId: "t-shared", threadTitle: "Shared", hour: 1, minute: 26, message: "single", codexHome: autoHome
        )
        let relayTask = try CodexResumeAutomation.schedule(
            threadId: "t-shared", threadTitle: "Shared", hour: 1, minute: 26, message: "relay", codexHome: autoHome, managedId: "tg-relay-demo"
        )
        expect(!singleTask.isManagedByRelay, "single task must not be relay managed")
        expect(relayTask.isManagedByRelay, "relay task must be relay managed")
        let all = CodexResumeAutomation.listActiveTasks(codexHome: autoHome)
        expect(all.count == 2, "single and relay automation files must coexist")

        // 6. State store round-trip
        let stateURL = tempRoot.appendingPathComponent("codex_relay_state.json")
        let payload = CodexRelayPersistentState(
            version: 1,
            relayJob: job,
            pendingSingleSwitches: [CodexSingleSwitchBinding(automationId: singleTask.id, targetAccountId: "acct-b", targetNumber: 2, targetEpoch: tNow + 600, createdAt: tNow)]
        )
        try CodexRelayStateStore.save(payload, to: stateURL)
        let loaded = CodexRelayStateStore.load(from: stateURL)
        expect(loaded == payload, "state store round-trip must match")

        // 7. Regression guards from independent review
        // 7a. Self-running conversation must NEVER trigger switchAccount in waitingQuota / waitingIdle / scheduled
        var selfRunWait = decWait.job
        let decSelfWait = CodexRelayPlanner.evaluateTick(
            job: selfRunWait,
            observation: CodexThreadObservation(state: .running, lastEventTimestampMs: 4100, lastStartedTimestampMs: 4100),
            otherThreadsBusy: false, standaloneCLIBusy: false, desktopRunning: true,
            accounts: [acctA, acctBReady], activeAccountId: "acct-a", now: tNow + 60
        )
        expect(decSelfWait.job.phase == .running && decSelfWait.effects.isEmpty, "waitingQuota must not self-interrupt running thread")

        var selfRunIdle = decIdle.job
        let decSelfIdle = CodexRelayPlanner.evaluateTick(
            job: selfRunIdle,
            observation: CodexThreadObservation(state: .running, lastEventTimestampMs: 5100, lastStartedTimestampMs: 5100),
            otherThreadsBusy: false, standaloneCLIBusy: false, desktopRunning: true,
            accounts: [acctA, acctBReady], activeAccountId: "acct-a", now: tNow + 60
        )
        expect(decSelfIdle.job.phase == .running && decSelfIdle.effects.isEmpty, "waitingIdle must not self-interrupt running thread")

        // 7b. Large rollout (>256KB) with multibyte UTF-8 still finds task_started by expanding tail window
        let bigRollout = tempRoot.appendingPathComponent("r-big-utf8.jsonl")
        let chinesePad = String(repeating: "中文输出测试", count: 55_000)
        try writeJSONL([
            #"{"timestamp":"2026-12-30T01:30:00Z","type":"event_msg","payload":{"type":"task_started"}}"#,
            "{\"timestamp\":\"2026-12-30T01:31:00Z\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"text\":\"\(chinesePad)\"}}",
        ], to: bigRollout)
        let obsBig = CodexThreadObserver.observeRolloutFile(bigRollout)
        expect(obsBig.state == .running, "large UTF-8 rollout must still detect running task_started")

        // 7c. Executed automation cannot be resurrected by update()
        let codexDBDir = autoHome.appendingPathComponent("sqlite", isDirectory: true)
        try fm.createDirectory(at: codexDBDir, withIntermediateDirectories: true)
        var adb: OpaquePointer?
        expect(sqlite3_open(codexDBDir.appendingPathComponent("codex.db").path, &adb) == SQLITE_OK && adb != nil, "open codex.db")
        expect(sqlite3_exec(adb, "CREATE TABLE automations (id TEXT PRIMARY KEY, status TEXT, last_run_at INTEGER, next_run_at INTEGER, updated_at INTEGER);", nil, nil, nil) == SQLITE_OK, "create automations table")
        let insAuto = "INSERT INTO automations VALUES ('\(singleTask.id)', 'ACTIVE', \(singleTask.updatedAtMs + 1000), NULL, \(singleTask.updatedAtMs + 1000));"
        expect(sqlite3_exec(adb, insAuto, nil, nil, nil) == SQLITE_OK, "insert executed automation row")
        sqlite3_close(adb)
        var rejectedExecuted = false
        do {
            _ = try CodexResumeAutomation.update(id: singleTask.id, hour: 5, minute: 0, message: "revive", codexHome: autoHome)
        } catch {
            rejectedExecuted = true
        }
        expect(rejectedExecuted, "update() must reject already-executed automation")

        // 7d. TOML escaping handles control characters cleanly
        let ctrlTask = try CodexResumeAutomation.schedule(
            threadId: "t-ctrl", threadTitle: "Ctrl", hour: 2, minute: 15, message: "a\u{0007}b\u{0008}c\nend", codexHome: autoHome
        )
        let ctrlRaw = try String(contentsOf: autoHome.appendingPathComponent("automations/\(ctrlTask.id)/automation.toml"), encoding: .utf8)
        expect(ctrlRaw.contains("\\u0007") && ctrlRaw.contains("\\b"), "control chars must be escaped in TOML")

        // 8. Signed-in account preferred when starting with both accounts ready
        let acct1Live = CodexRelayAccountReading(accountId: "acct-a", number: 1, isSignedIn: true, hasSavedSlice: true, fiveHourUsed: 45, fiveHourResetAt: tNow + 7200, weekUsed: 48, weekResetAt: tNow + 86_400)
        let acct2Idle = CodexRelayAccountReading(accountId: "acct-b", number: 2, isSignedIn: false, hasSavedSlice: true, fiveHourUsed: 10, fiveHourResetAt: tNow + 7200, weekUsed: 20, weekResetAt: tNow + 86_400)
        expect(CodexRelayPlanner.selectNextAccount(participants: ["acct-a", "acct-b"], accounts: [acct1Live, acct2Idle], excluding: nil, now: tNow) == .readyNow(accountId: "acct-a"), "must prefer signed-in account over idle account when both ready")

        // 9. Unlimited rounds (maxRounds == 0) never stop on round count
        var unlimJob = decRun.job
        unlimJob.maxRounds = 0
        unlimJob.completedRounds = 10
        expect(unlimJob.isUnlimitedRounds && !unlimJob.reachedRoundLimit, "maxRounds 0 means unlimited")
        let decUnlim = CodexRelayPlanner.evaluateTick(
            job: unlimJob,
            observation: CodexThreadObservation(state: .completedUsageLimit, lastEventTimestampMs: 9000, lastStartedTimestampMs: 2000, latestFiveHourUsed: 100, latestFiveHourResetAt: tNow + 7200),
            otherThreadsBusy: false, standaloneCLIBusy: false, desktopRunning: true,
            accounts: [acctA, acctBReady], activeAccountId: "acct-a", now: tNow + 20
        )
        expect(decUnlim.job.phase == .switching && decUnlim.job.completedRounds == 11, "unlimited job must keep switching past round 10")

        // 10. Manual start during .scheduled cancels stale future automation and separates current/next
        var schedJob = CodexRelayJob(
            id: "job-sched-cancel",
            threadId: "t-main",
            threadTitle: "Test",
            prompt: "continue",
            participantAccountIds: ["acct-a", "acct-b"],
            triggerMode: .onLimitOnly,
            maxRounds: 0,
            phase: .scheduled,
            currentAccountId: "acct-a",
            nextAccountId: "acct-b",
            nextActionAt: tNow + 600,
            scheduledAutomationId: "tg-relay-canceltest",
            roundBaselineTimestampMs: 1000,
            createdAt: tNow,
            updatedAt: tNow
        )
        let decEarlyStart = CodexRelayPlanner.evaluateTick(
            job: schedJob,
            observation: CodexThreadObservation(state: .running, lastEventTimestampMs: 1500, lastStartedTimestampMs: 1500),
            otherThreadsBusy: false, standaloneCLIBusy: false, desktopRunning: true,
            accounts: [acct1Live, acctBReady], activeAccountId: "acct-a", now: tNow + 10
        )
        expect(decEarlyStart.job.phase == .running, "early start moves to running")
        expect(decEarlyStart.job.currentAccountId == "acct-a" && decEarlyStart.job.nextAccountId == "acct-b", "current and next accounts stay distinct")
        expect(decEarlyStart.effects.contains { if case .cancelAutomation(let id) = $0 { return id == "tg-relay-canceltest" }; return false }, "early start must cancel stale scheduled automation")

        // 11. .scheduled honors currentAccountId (not nextAccountId) when deciding whether switch is needed
        schedJob.nextActionAt = tNow + 30
        let decNoSwitch = CodexRelayPlanner.evaluateTick(
            job: schedJob,
            observation: CodexThreadObservation(state: .idle, lastEventTimestampMs: 500),
            otherThreadsBusy: false, standaloneCLIBusy: false, desktopRunning: true,
            accounts: [acct1Live, acctBReady], activeAccountId: "acct-a", now: tNow
        )
        expect(decNoSwitch.job.phase == .scheduled && decNoSwitch.effects.isEmpty, "scheduled on active account must not switch to nextAccountId")

        // 12. >12MB rollout still detects task_started across multiple 2MB raw-byte backward chunks
        let hugeRollout = tempRoot.appendingPathComponent("r-huge-12mb.jsonl")
        try fm.createDirectory(at: hugeRollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: hugeRollout.path, contents: nil)
        let hugeHandle = try FileHandle(forWritingTo: hugeRollout)
        let startedISO = "2026-12-30T01:57:10.875Z"
        let expectedStartedMs = CodexThreadObserver.parseTimestampMs(startedISO)!
        try hugeHandle.write(contentsOf: Data("{\"timestamp\":\"\(startedISO)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}\n".utf8))
        let padChunk = Data((String(repeating: "{\"timestamp\":\"2026-12-30T02:00:00Z\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"text\":\"\(String(repeating: "测", count: 300))\"}}\n", count: 500)).utf8)
        var writtenBytes = 0
        while writtenBytes < 13 * 1024 * 1024 {
            try hugeHandle.write(contentsOf: padChunk)
            writtenBytes += padChunk.count
        }
        try hugeHandle.close()
        let obsHuge = CodexThreadObserver.observeRolloutFile(hugeRollout)
        expect(obsHuge.state == .running, ">12MB rollout must still detect task_started")
        expect(obsHuge.lastStartedTimestampMs == expectedStartedMs, ">12MB rollout must return exact task_started timestamp")

        // 12b. Hot-file fallback returns .running when tail has in-turn activity and fresh mtime
        let hotRollout = tempRoot.appendingPathComponent("r-hot.jsonl")
        try writeJSONL([
            #"{"timestamp":"2026-12-30T02:07:00Z","type":"event_msg","payload":{"type":"item_completed"}}"#,
        ], to: hotRollout)
        expect(CodexThreadObserver.observeRolloutFile(hotRollout).state == .running, "fresh in-turn rollout must fall back to running")

        // 12c. task_complete with unknown error looks back 1 extra chunk for token_count >= 99.5
        let errRollout = tempRoot.appendingPathComponent("r-err-lookback.jsonl")
        let errPad = String(repeating: "x", count: 300_000)
        try writeJSONL([
            #"{"timestamp":"2026-12-30T01:58:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":100.0,"resets_at":1798580000}}}}"#,
            "{\"timestamp\":\"2026-12-30T01:59:00Z\",\"type\":\"response_item\",\"payload\":{\"text\":\"\(errPad)\"}}",
            #"{"timestamp":"2026-12-30T02:00:00Z","type":"event_msg","payload":{"type":"task_complete","error":{"message":"unexpected stop"}}}"#,
        ], to: errRollout)
        expect(CodexThreadObserver.observeRolloutFile(errRollout).state == .completedUsageLimit, "unknown error with 100% token_count in previous chunk must classify as usage limit")

        // 13. startedBeforeSchedule cancels stale automation even after scheduledAt - 15
        var lateSchedJob = schedJob
        lateSchedJob.nextActionAt = tNow - 60
        lateSchedJob.scheduledAutomationId = "tg-relay-stale-cancel"
        let decLateCancel = CodexRelayPlanner.evaluateTick(
            job: lateSchedJob,
            observation: CodexThreadObservation(state: .running, lastEventTimestampMs: Int64((tNow - 500) * 1000), lastStartedTimestampMs: Int64((tNow - 500) * 1000)),
            otherThreadsBusy: false, standaloneCLIBusy: false, desktopRunning: true,
            accounts: [acct1Live, acctBReady], activeAccountId: "acct-a", now: tNow
        )
        expect(decLateCancel.job.phase == .running, "startedBeforeSchedule moves to running")
        expect(decLateCancel.effects.contains { if case .cancelAutomation(let id) = $0 { return id == "tg-relay-stale-cancel" }; return false }, "startedBeforeSchedule must cancel stale automation")

        // 14. buildTimeline: exact vs projected 5h windows, waitingQuota, and finite maxRounds truncation
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let tlNow = Int(utcCal.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 2, minute: 6, second: 0))!.timeIntervalSince1970)
        let tlAcct1Reset = Int(utcCal.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 6, minute: 27, second: 0))!.timeIntervalSince1970)
        let tlAcct2Reset = Int(utcCal.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 4, minute: 41, second: 0))!.timeIntervalSince1970)
        let tlAcct1Run = CodexRelayAccountReading(accountId: "acct-a", number: 1, isSignedIn: true, hasSavedSlice: true, fiveHourUsed: 61, fiveHourResetAt: tlAcct1Reset, weekUsed: 51, weekResetAt: tlNow + 86_400)
        let tlAcct2Wait = CodexRelayAccountReading(accountId: "acct-b", number: 2, isSignedIn: false, hasSavedSlice: true, fiveHourUsed: 100, fiveHourResetAt: tlAcct2Reset, weekUsed: 40, weekResetAt: tlNow + 86_400)

        let tlRunJob = CodexRelayJob(
            id: "tl-run", threadId: "t-main", threadTitle: "Test", prompt: "go",
            participantAccountIds: ["acct-a", "acct-b"], triggerMode: .onLimitOnly, maxRounds: 0,
            phase: .running, completedRounds: 0, currentAccountId: "acct-a", nextAccountId: "acct-b",
            nextActionAt: tlAcct2Reset + 60, createdAt: tlNow, updatedAt: tlNow
        )
        let runSteps = CodexRelayPlanner.buildTimeline(job: tlRunJob, accounts: [tlAcct1Run, tlAcct2Wait], now: tlNow, maxSteps: 4, calendar: utcCal)
        expect(runSteps.count == 4, "running timeline must emit 4 steps")
        expect(runSteps[0].accountNumber == 1 && runSteps[0].status == .active && runSteps[0].timeLabel == "运行中" && runSteps[0].detail.contains("39%") && runSteps[0].detail.contains("06:27"), "step 0 running acct 1")
        expect(runSteps[1].accountNumber == 2 && runSteps[1].timeLabel == "04:42" && !runSteps[1].isProjected, "step 1 exact acct 2 at 04:42")
        expect(runSteps[2].accountNumber == 1 && runSteps[2].timeLabel == "06:28" && !runSteps[2].isProjected, "step 2 exact acct 1 at 06:28")
        expect(runSteps[3].accountNumber == 2 && runSteps[3].timeLabel == "约 09:42" && runSteps[3].isProjected && runSteps[3].detail.contains("持续循环"), "step 3 projected acct 2 at 09:42")

        let tlWaitJob = CodexRelayJob(
            id: "tl-wait", threadId: "t-main", threadTitle: "Test", prompt: "go",
            participantAccountIds: ["acct-a", "acct-b"], triggerMode: .onLimitOnly, maxRounds: 0,
            phase: .waitingQuota, completedRounds: 1, currentAccountId: "acct-a", nextAccountId: "acct-b",
            nextActionAt: tlAcct2Reset + 60, createdAt: tlNow, updatedAt: tlNow
        )
        let tlAcct1Full = CodexRelayAccountReading(accountId: "acct-a", number: 1, isSignedIn: true, hasSavedSlice: true, fiveHourUsed: 100, fiveHourResetAt: tlAcct1Reset, weekUsed: 51, weekResetAt: tlNow + 86_400)
        let waitSteps = CodexRelayPlanner.buildTimeline(job: tlWaitJob, accounts: [tlAcct1Full, tlAcct2Wait], now: tlNow, maxSteps: 4, calendar: utcCal)
        expect(waitSteps.count == 4, "waitingQuota timeline must emit 4 steps")
        expect(waitSteps[0].accountNumber == 1 && waitSteps[0].status == .done && waitSteps[0].timeLabel == "已用满", "wait step 0 done acct 1")
        expect(waitSteps[1].accountNumber == 2 && waitSteps[1].status == .active && waitSteps[1].timeLabel == "04:42", "wait step 1 active acct 2")
        expect(waitSteps[2].accountNumber == 1 && waitSteps[2].timeLabel == "06:28" && !waitSteps[2].isProjected, "wait step 2 exact acct 1")
        expect(waitSteps[3].accountNumber == 2 && waitSteps[3].timeLabel == "约 09:42" && waitSteps[3].isProjected, "wait step 3 projected acct 2")

        var tlFiniteJob = tlWaitJob
        tlFiniteJob.maxRounds = 2
        let finiteSteps = CodexRelayPlanner.buildTimeline(job: tlFiniteJob, accounts: [tlAcct1Full, tlAcct2Wait], now: tlNow, maxSteps: 4, calendar: utcCal)
        expect(finiteSteps.count == 2, "finite maxRounds=2 with completed=1 must truncate to 2 steps")
        expect(finiteSteps[1].detail.contains("到达上限收手"), "last finite step must mention cap stop")

        print("codex relay core checks passed")
    }
}
