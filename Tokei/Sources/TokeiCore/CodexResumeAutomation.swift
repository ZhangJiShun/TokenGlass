import Foundation
import SQLite3

public struct CodexLocalThread: Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var projectName: String
    public var cwd: String?
    public var updatedAt: Int

    public init(id: String, title: String, projectName: String, cwd: String?, updatedAt: Int) {
        self.id = id
        self.title = title
        self.projectName = projectName
        self.cwd = cwd
        self.updatedAt = updatedAt
    }
}

public struct CodexResumeTime: Equatable, Sendable {
    public var hour: Int
    public var minute: Int

    public init(hour: Int, minute: Int) {
        self.hour = max(0, min(23, hour))
        self.minute = max(0, min(59, minute))
    }

    public var hhmm: String {
        String(format: "%02d:%02d", hour, minute)
    }

    public func adding(minutes delta: Int) -> CodexResumeTime {
        let total = ((hour * 60 + minute + delta) % 1440 + 1440) % 1440
        return CodexResumeTime(hour: total / 60, minute: total % 60)
    }
}

public struct CodexResumeTask: Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var targetThreadId: String
    public var threadTitle: String
    public var prompt: String
    public var hour: Int
    public var minute: Int
    public var rrule: String
    public var status: String
    public var createdAtMs: Int64
    public var updatedAtMs: Int64
    public var isManagedByTokenGlass: Bool
    public var isManagedByRelay: Bool {
        id.hasPrefix(CodexResumeAutomation.relayManagedIdPrefix)
    }

    public init(
        id: String,
        name: String,
        targetThreadId: String,
        threadTitle: String,
        prompt: String,
        hour: Int,
        minute: Int,
        rrule: String,
        status: String,
        createdAtMs: Int64,
        updatedAtMs: Int64,
        isManagedByTokenGlass: Bool
    ) {
        self.id = id
        self.name = name
        self.targetThreadId = targetThreadId
        self.threadTitle = threadTitle
        self.prompt = prompt
        self.hour = hour
        self.minute = minute
        self.rrule = rrule
        self.status = status
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.isManagedByTokenGlass = isManagedByTokenGlass
    }

    public var hhmm: String {
        String(format: "%02d:%02d", hour, minute)
    }

    public func nextOccurrenceLabel(now: Date = Date(), calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.hour, .minute], from: now)
        let nowMinutes = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        let targetMinutes = hour * 60 + minute
        return targetMinutes > nowMinutes ? "今天 \(hhmm)" : "明天 \(hhmm)"
    }
}

public enum CodexResumeError: Error, LocalizedError, Equatable {
    case invalidId
    case invalidThreadId
    case notFound
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidId: return "任务编号无效"
        case .invalidThreadId: return "请先选择一个有效的对话"
        case .notFound: return "未找到对应的定时任务"
        case .ioFailed(let message): return message.isEmpty ? "写入定时任务失败" : message
        }
    }
}

/// 读写本机 Codex `~/.codex/automations/<id>/automation.toml` 一次性 heartbeat 定时任务。
/// 直接与 Codex 桌面端「定时任务」入口共用同一份文件，0 额度即可创建、编辑时间与内容、取消。
public enum CodexResumeAutomation {
    public static let managedIdPrefix = "tg-resume-"
    public static let relayManagedIdPrefix = "tg-relay-"
    public static let defaultMessage = "继续任务"
    private static let tomlFilename = "automation.toml"

    public static func isValidAutomationId(_ id: String) -> Bool {
        !id.isEmpty && id != "." && id != ".." && !id.contains("/") && !id.contains("\\")
    }

    public static func buildRRule(hour: Int, minute: Int) -> String {
        let h = max(0, min(23, hour))
        let m = max(0, min(59, minute))
        return "FREQ=DAILY;BYHOUR=\(h);BYMINUTE=\(m);BYSECOND=0;COUNT=1"
    }

    public static func parseRRuleTime(_ rrule: String) -> (hour: Int, minute: Int, isOneShot: Bool)? {
        var hour: Int?
        var minute: Int?
        var count: Int?
        for rawPart in rrule.split(separator: ";") {
            let pieces = rawPart.split(separator: "=", maxSplits: 1)
            guard pieces.count == 2 else { continue }
            let key = pieces[0].trimmingCharacters(in: .whitespaces).uppercased()
            let val = pieces[1].trimmingCharacters(in: .whitespaces)
            switch key {
            case "BYHOUR":
                guard let v = Int(val), (0...23).contains(v) else { return nil }
                hour = v
            case "BYMINUTE":
                guard let v = Int(val), (0...59).contains(v) else { return nil }
                minute = v
            case "COUNT":
                count = Int(val)
            default:
                break
            }
        }
        guard let h = hour, let m = minute else { return nil }
        return (h, m, count == 1)
    }

    /// 严格落在重置时刻后的 1～60 秒整分（如 01:05:47 → 01:06，01:05:00 → 01:06）。
    public static func recommendedTime(
        resetEpoch: Int,
        now: Int = Int(Date().timeIntervalSince1970),
        calendar: Calendar = .current
    ) -> CodexResumeTime? {
        guard resetEpoch > now else { return nil }
        let targetEpoch = ((resetEpoch / 60) + 1) * 60
        let comps = calendar.dateComponents([.hour, .minute], from: Date(timeIntervalSince1970: TimeInterval(targetEpoch)))
        guard let h = comps.hour, let m = comps.minute else { return nil }
        return CodexResumeTime(hour: h, minute: m)
    }

    public static func nextWholeMinuteEpoch(after epoch: Int, minimumLeadSeconds: Int = 20) -> Int {
        ((epoch + max(0, minimumLeadSeconds)) / 60 + 1) * 60
    }

    public static func hourMinute(forEpoch epoch: Int, calendar: Calendar = .current) -> CodexResumeTime {
        let comps = calendar.dateComponents([.hour, .minute], from: Date(timeIntervalSince1970: TimeInterval(epoch)))
        return CodexResumeTime(hour: comps.hour ?? 0, minute: comps.minute ?? 0)
    }

    public static func listRecentThreads(
        codexHome: URL = TokeiPaths.codexHomeDir(),
        limit: Int = 8
    ) -> [CodexLocalThread] {
        let clampedLimit = max(1, min(50, limit))
        let catalogThreads = readCatalogThreads(codexHome: codexHome, limit: clampedLimit)
        if !catalogThreads.isEmpty {
            return catalogThreads
        }
        return readState5Threads(codexHome: codexHome, limit: clampedLimit)
    }

    public static func listActiveTasks(
        codexHome: URL = TokeiPaths.codexHomeDir()
    ) -> [CodexResumeTask] {
        let fm = FileManager.default
        let automationsDir = codexHome.appendingPathComponent("automations", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(
            at: automationsDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let dbStates = readAutomationDBStates(codexHome: codexHome)
        let titleLookup = readThreadTitleLookup(codexHome: codexHome)
        var tasks: [CodexResumeTask] = []

        for dir in entries {
            let dirName = dir.lastPathComponent
            guard isValidAutomationId(dirName) else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let tomlURL = dir.appendingPathComponent(tomlFilename)
            guard let text = try? String(contentsOf: tomlURL, encoding: .utf8) else { continue }
            guard let parsed = parseTOMLFields(text) else { continue }
            guard let id = parsed.strings["id"], id == dirName, isValidAutomationId(id) else { continue }
            guard parsed.strings["kind"] == "heartbeat",
                  parsed.strings["status"] == "ACTIVE",
                  let targetThreadId = parsed.strings["target_thread_id"],
                  !targetThreadId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let rrule = parsed.strings["rrule"],
                  let schedule = parseRRuleTime(rrule),
                  schedule.isOneShot else {
                continue
            }

            let createdAtMs = parsed.ints["created_at"] ?? 0
            let updatedAtMs = parsed.ints["updated_at"] ?? 0

            if let dbState = dbStates[id], dbState.updatedAtMs >= updatedAtMs {
                if dbState.status != "ACTIVE" { continue }
                if dbState.lastRunAtMs != nil && dbState.nextRunAtMs == nil { continue }
            }

            let name = parsed.strings["name"] ?? id
            let prompt = parsed.strings["prompt"] ?? ""
            let threadTitle = titleLookup[targetThreadId] ?? name
            tasks.append(CodexResumeTask(
                id: id,
                name: name,
                targetThreadId: targetThreadId,
                threadTitle: threadTitle,
                prompt: prompt,
                hour: schedule.hour,
                minute: schedule.minute,
                rrule: rrule,
                status: "ACTIVE",
                createdAtMs: createdAtMs,
                updatedAtMs: updatedAtMs,
                isManagedByTokenGlass: id.hasPrefix(managedIdPrefix) || id.hasPrefix(relayManagedIdPrefix)
            ))
        }

        return tasks.sorted { a, b in
            if a.hour != b.hour { return a.hour < b.hour }
            if a.minute != b.minute { return a.minute < b.minute }
            return a.updatedAtMs > b.updatedAtMs
        }
    }

    @discardableResult
    public static func schedule(
        threadId: String,
        threadTitle: String,
        hour: Int,
        minute: Int,
        message: String,
        codexHome: URL = TokeiPaths.codexHomeDir(),
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        managedId: String? = nil
    ) throws -> CodexResumeTask {
        let cleanThreadId = threadId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanThreadId.isEmpty else { throw CodexResumeError.invalidThreadId }

        let trimmedMsg = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanMsg = trimmedMsg.isEmpty ? defaultMessage : trimmedMsg
        let clampedHour = max(0, min(23, hour))
        let clampedMinute = max(0, min(59, minute))
        let rrule = buildRRule(hour: clampedHour, minute: clampedMinute)

        let id: String
        let createdAtMs: Int64
        if let managedId, !managedId.isEmpty {
            guard isValidAutomationId(managedId) else { throw CodexResumeError.invalidId }
            id = managedId
            let existingManaged = listActiveTasks(codexHome: codexHome).first { $0.id == managedId }
            createdAtMs = existingManaged?.createdAtMs ?? nowMs
        } else {
            let existing = listActiveTasks(codexHome: codexHome).first {
                !$0.isManagedByRelay
                    && $0.isManagedByTokenGlass
                    && $0.targetThreadId == cleanThreadId
                    && $0.hour == clampedHour
                    && $0.minute == clampedMinute
            }
            id = existing?.id ?? "\(managedIdPrefix)\(UUID().uuidString.lowercased())"
            createdAtMs = existing?.createdAtMs ?? nowMs
        }
        let cleanedTitle = sanitizeTitle(threadTitle)
        let shortTitle = String(cleanedTitle.prefix(28))
        let name = shortTitle.isEmpty ? "恢复后继续任务" : "恢复后继续 · \(shortTitle)"

        let toml = serializeTOML(
            id: id,
            name: name,
            prompt: cleanMsg,
            status: "ACTIVE",
            rrule: rrule,
            targetThreadId: cleanThreadId,
            createdAtMs: createdAtMs,
            updatedAtMs: nowMs
        )

        let fileURL = codexHome
            .appendingPathComponent("automations", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent(tomlFilename)

        do {
            try AtomicFileStore.writePrivate(
                Data(toml.utf8),
                to: fileURL,
                createParentDirectory: true,
                syncDirectory: true
            )
        } catch {
            throw CodexResumeError.ioFailed(error.localizedDescription)
        }

        return CodexResumeTask(
            id: id,
            name: name,
            targetThreadId: cleanThreadId,
            threadTitle: cleanedTitle.isEmpty ? name : cleanedTitle,
            prompt: cleanMsg,
            hour: clampedHour,
            minute: clampedMinute,
            rrule: rrule,
            status: "ACTIVE",
            createdAtMs: createdAtMs,
            updatedAtMs: nowMs,
            isManagedByTokenGlass: id.hasPrefix(managedIdPrefix) || id.hasPrefix(relayManagedIdPrefix)
        )
    }

    @discardableResult
    public static func update(
        id: String,
        hour: Int,
        minute: Int,
        message: String? = nil,
        codexHome: URL = TokeiPaths.codexHomeDir(),
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> CodexResumeTask {
        guard isValidAutomationId(id) else { throw CodexResumeError.invalidId }
        let fileURL = codexHome
            .appendingPathComponent("automations", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent(tomlFilename)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw CodexResumeError.notFound
        }
        let original: String
        do {
            original = try String(contentsOf: fileURL, encoding: .utf8)
        } catch {
            throw CodexResumeError.ioFailed(error.localizedDescription)
        }
        let originalUpdatedMs = parseTOMLFields(original)?.ints["updated_at"] ?? 0
        if let dbState = readAutomationDBStates(codexHome: codexHome)[id],
           dbState.updatedAtMs >= originalUpdatedMs,
           (dbState.status != "ACTIVE" || (dbState.lastRunAtMs != nil && dbState.nextRunAtMs == nil)) {
            throw CodexResumeError.ioFailed("该定时任务已执行或已暂停，请重新新建续跑任务")
        }

        let clampedHour = max(0, min(23, hour))
        let clampedMinute = max(0, min(59, minute))
        let newRRule = buildRRule(hour: clampedHour, minute: clampedMinute)

        var updates: [(String, String)] = [
            ("rrule", tomlString(newRRule)),
            ("status", tomlString("ACTIVE")),
            ("updated_at", "\(nowMs)"),
        ]
        if let message {
            let trimmedMsg = message.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanMsg = trimmedMsg.isEmpty ? defaultMessage : trimmedMsg
            updates.insert(("prompt", tomlString(cleanMsg)), at: 0)
        }

        let updatedText = replacingTOMLKeys(
            in: original,
            updates: updates
        )

        do {
            try AtomicFileStore.writePrivate(
                Data(updatedText.utf8),
                to: fileURL,
                createParentDirectory: true,
                syncDirectory: true
            )
        } catch {
            throw CodexResumeError.ioFailed(error.localizedDescription)
        }

        let parsed = parseTOMLFields(updatedText)
        let targetThreadId = parsed?.strings["target_thread_id"] ?? ""
        let name = parsed?.strings["name"] ?? id
        let prompt = parsed?.strings["prompt"] ?? ""
        let createdAtMs = parsed?.ints["created_at"] ?? nowMs
        let titleLookup = readThreadTitleLookup(codexHome: codexHome)
        let threadTitle = titleLookup[targetThreadId] ?? name

        return CodexResumeTask(
            id: id,
            name: name,
            targetThreadId: targetThreadId,
            threadTitle: threadTitle,
            prompt: prompt,
            hour: clampedHour,
            minute: clampedMinute,
            rrule: newRRule,
            status: "ACTIVE",
            createdAtMs: createdAtMs,
            updatedAtMs: nowMs,
            isManagedByTokenGlass: id.hasPrefix(managedIdPrefix) || id.hasPrefix(relayManagedIdPrefix)
        )
    }

    public static func cancel(
        id: String,
        codexHome: URL = TokeiPaths.codexHomeDir()
    ) throws {
        guard isValidAutomationId(id) else { throw CodexResumeError.invalidId }
        let dirURL = codexHome
            .appendingPathComponent("automations", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
        guard FileManager.default.fileExists(atPath: dirURL.path) else { return }
        do {
            try FileManager.default.removeItem(at: dirURL)
        } catch {
            throw CodexResumeError.ioFailed(error.localizedDescription)
        }
    }

    // MARK: - SQLite Readers (Strictly Read-Only)

    private struct DBAutomationState {
        var status: String
        var lastRunAtMs: Int64?
        var nextRunAtMs: Int64?
        var updatedAtMs: Int64
    }

    private static func readCatalogThreads(codexHome: URL, limit: Int) -> [CodexLocalThread] {
        let dbURL = codexHome.appendingPathComponent("sqlite/codex.db")
        guard let db = openReadOnly(dbURL) else { return [] }
        defer { sqlite3_close(db) }

        let sql = """
        SELECT thread_id, display_title, cwd,
               CAST(CASE WHEN source_updated_at > 100000000000 THEN source_updated_at / 1000 ELSE source_updated_at END AS INTEGER)
        FROM local_thread_catalog
        WHERE host_id = 'local' AND missing_candidate = 0 AND trim(display_title) != ''
        ORDER BY source_recency_at DESC, source_updated_at DESC
        LIMIT ?
        """
        return queryThreads(db: db, sql: sql, limit: limit)
    }

    private static func readState5Threads(codexHome: URL, limit: Int) -> [CodexLocalThread] {
        let dbURL = codexHome.appendingPathComponent("state_5.sqlite")
        guard let db = openReadOnly(dbURL) else { return [] }
        defer { sqlite3_close(db) }

        let sql = """
        SELECT id, title, cwd, updated_at
        FROM threads
        WHERE archived = 0 AND trim(title) != ''
        ORDER BY updated_at DESC
        LIMIT ?
        """
        return queryThreads(db: db, sql: sql, limit: limit)
    }

    private static func queryThreads(db: OpaquePointer, sql: String, limit: Int) -> [CodexLocalThread] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))

        var out: [CodexLocalThread] = []
        var seen = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = columnText(stmt, 0), !id.isEmpty, !seen.contains(id),
                  let rawTitle = columnText(stmt, 1) else { continue }
            let title = sanitizeTitle(rawTitle)
            guard !title.isEmpty else { continue }
            let cwd = columnText(stmt, 2)
            let projectName = projectNameFromCwd(cwd)
            let updatedAt = Int(sqlite3_column_int64(stmt, 3))
            seen.insert(id)
            out.append(CodexLocalThread(id: id, title: title, projectName: projectName, cwd: cwd, updatedAt: updatedAt))
        }
        return out
    }

    private static func readAutomationDBStates(codexHome: URL) -> [String: DBAutomationState] {
        let dbURL = codexHome.appendingPathComponent("sqlite/codex.db")
        guard let db = openReadOnly(dbURL) else { return [:] }
        defer { sqlite3_close(db) }

        let sql = "SELECT id, status, last_run_at, next_run_at, updated_at FROM automations"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [:] }
        defer { sqlite3_finalize(stmt) }

        var map: [String: DBAutomationState] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = columnText(stmt, 0), let status = columnText(stmt, 1) else { continue }
            let lastRun: Int64? = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 2)
            let nextRun: Int64? = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 3)
            let updatedAt = sqlite3_column_int64(stmt, 4)
            map[id] = DBAutomationState(status: status, lastRunAtMs: lastRun, nextRunAtMs: nextRun, updatedAtMs: updatedAt)
        }
        return map
    }

    private static func readThreadTitleLookup(codexHome: URL) -> [String: String] {
        var lookup: [String: String] = [:]
        if let db = openReadOnly(codexHome.appendingPathComponent("state_5.sqlite")) {
            defer { sqlite3_close(db) }
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT id, title FROM threads WHERE trim(title) != ''", -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let id = columnText(stmt, 0), let raw = columnText(stmt, 1) {
                        let cleaned = sanitizeTitle(raw)
                        if !cleaned.isEmpty { lookup[id] = cleaned }
                    }
                }
            }
        }
        if let db = openReadOnly(codexHome.appendingPathComponent("sqlite/codex.db")) {
            defer { sqlite3_close(db) }
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT thread_id, display_title FROM local_thread_catalog WHERE host_id = 'local' AND trim(display_title) != ''",
                -1, &stmt, nil
            ) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let id = columnText(stmt, 0), let raw = columnText(stmt, 1) {
                        let cleaned = sanitizeTitle(raw)
                        if !cleaned.isEmpty { lookup[id] = cleaned }
                    }
                }
            }
        }
        return lookup
    }

    private static func openReadOnly(_ url: URL) -> OpaquePointer? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        sqlite3_busy_timeout(db, 300)
        return db
    }

    private static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard let cstr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cstr)
    }

    private static func sanitizeTitle(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func projectNameFromCwd(_ cwd: String?) -> String {
        guard let cwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty else {
            return "本地"
        }
        let last = URL(fileURLWithPath: cwd).lastPathComponent
        return last.isEmpty || last == "/" ? "本地" : last
    }

    // MARK: - TOML Helpers (Exact Codex Automation Format)

    private struct ParsedTOML {
        var strings: [String: String] = [:]
        var ints: [String: Int64] = [:]
    }

    private static func tomlString(_ value: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x5C: escaped.append("\\\\")
            case 0x22: escaped.append("\\\"")
            case 0x08: escaped.append("\\b")
            case 0x09: escaped.append("\\t")
            case 0x0A: escaped.append("\\n")
            case 0x0C: escaped.append("\\f")
            case 0x0D: escaped.append("\\r")
            case 0x00...0x1F, 0x7F:
                escaped.append(String(format: "\\u%04X", scalar.value))
            default:
                escaped.unicodeScalars.append(scalar)
            }
        }
        return "\"\(escaped)\""
    }

    private static func serializeTOML(
        id: String,
        name: String,
        prompt: String,
        status: String,
        rrule: String,
        targetThreadId: String,
        createdAtMs: Int64,
        updatedAtMs: Int64
    ) -> String {
        [
            "version = 1",
            "id = \(tomlString(id))",
            "kind = \(tomlString("heartbeat"))",
            "name = \(tomlString(name))",
            "prompt = \(tomlString(prompt))",
            "status = \(tomlString(status))",
            "rrule = \(tomlString(rrule))",
            "target_thread_id = \(tomlString(targetThreadId))",
            "created_at = \(createdAtMs)",
            "updated_at = \(updatedAtMs)",
        ].joined(separator: "\n") + "\n"
    }

    private static func parseTOMLFields(_ raw: String) -> ParsedTOML? {
        var result = ParsedTOML()
        let content = raw.hasPrefix("\u{FEFF}") ? String(raw.dropFirst()) : raw
        for lineSub in content.split(whereSeparator: \.isNewline) {
            let trimmed = lineSub.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("[") { continue }
            guard let eqIdx = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces)
            let valPart = trimmed[trimmed.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, !valPart.isEmpty else { continue }
            if valPart.hasPrefix("\"") {
                guard let decoded = decodeTOMLBasicString(valPart) else { continue }
                result.strings[key] = decoded
            } else {
                let withoutComment = valPart.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? valPart
                let cleaned = withoutComment.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "")
                if let intVal = Int64(cleaned) {
                    result.ints[key] = intVal
                }
            }
        }
        return result
    }

    private static func decodeTOMLBasicString(_ raw: String) -> String? {
        guard raw.first == "\"" else { return nil }
        var out = ""
        var i = raw.index(after: raw.startIndex)
        var escaped = false
        while i < raw.endIndex {
            let ch = raw[i]
            if escaped {
                switch ch {
                case "\\": out.append("\\")
                case "\"": out.append("\"")
                case "n": out.append("\n")
                case "r": out.append("\r")
                case "t": out.append("\t")
                default: out.append(ch)
                }
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "\"" {
                return out
            } else {
                out.append(ch)
            }
            i = raw.index(after: i)
        }
        return nil
    }

    private static func replacingTOMLKeys(in original: String, updates: [(String, String)]) -> String {
        let updateMap = Dictionary(uniqueKeysWithValues: updates)
        var seen = Set<String>()
        let eol = original.contains("\r\n") ? "\r\n" : "\n"
        var lines = original.components(separatedBy: .newlines)
        while lines.last == "" { lines.removeLast() }

        for idx in lines.indices {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("[") { continue }
            guard let eqIdx = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces)
            if let replacement = updateMap[key] {
                lines[idx] = "\(key) = \(replacement)"
                seen.insert(key)
            }
        }
        for (key, value) in updates where !seen.contains(key) {
            lines.append("\(key) = \(value)")
        }
        return lines.joined(separator: eol) + eol
    }
}
