import Foundation
import SQLite3

// MARK: - Codex 多账号无人值守接力纯领域模型（零 UI 依赖）

public enum CodexRelayTriggerMode: String, Codable, Equatable, Sendable {
    /// 仅当回合因 5h/用量限额中断时才切号接力（默认，最省额度）。
    case onLimitOnly
    /// 只要 AI 回合停下且未手动中断，就按轮次继续切号接力。
    case everyTurnEnd
}

public enum CodexRelayPhase: String, Codable, Equatable, Sendable {
    case scheduled
    case running
    case waitingQuota
    case waitingIdle
    case switching
    case paused
    case completed
    case stoppedError

    public var isActive: Bool {
        switch self {
        case .scheduled, .running, .waitingQuota, .waitingIdle, .switching:
            return true
        case .paused, .completed, .stoppedError:
            return false
        }
    }
}

/// 单个参与接力账号的只读额度信息（不含令牌与邮箱）。
public struct CodexRelayAccountReading: Equatable, Sendable {
    public var accountId: String
    public var number: Int
    public var isSignedIn: Bool
    public var hasSavedSlice: Bool
    public var loginExpired: Bool
    public var fiveHourUsed: Double?
    public var fiveHourResetAt: Int?
    public var fiveHourStale: Bool
    public var weekUsed: Double?
    public var weekResetAt: Int?
    public var weekStale: Bool

    public init(
        accountId: String,
        number: Int,
        isSignedIn: Bool,
        hasSavedSlice: Bool,
        loginExpired: Bool = false,
        fiveHourUsed: Double? = nil,
        fiveHourResetAt: Int? = nil,
        fiveHourStale: Bool = false,
        weekUsed: Double? = nil,
        weekResetAt: Int? = nil,
        weekStale: Bool = false
    ) {
        self.accountId = accountId.lowercased()
        self.number = number
        self.isSignedIn = isSignedIn
        self.hasSavedSlice = hasSavedSlice
        self.loginExpired = loginExpired
        self.fiveHourUsed = fiveHourUsed
        self.fiveHourResetAt = fiveHourResetAt
        self.fiveHourStale = fiveHourStale
        self.weekUsed = weekUsed
        self.weekResetAt = weekResetAt
        self.weekStale = weekStale
    }
}

/// 持久化于 `~/.tokei/codex_relay_state.json` 的循环接力任务（零凭据、零邮箱）。
public struct CodexRelayJob: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var threadId: String
    public var threadTitle: String
    public var prompt: String
    public var participantAccountIds: [String]
    public var triggerMode: CodexRelayTriggerMode
    public var maxRounds: Int
    public var keepAwake: Bool
    public var phase: CodexRelayPhase
    public var completedRounds: Int
    public var currentAccountId: String?
    public var nextAccountId: String?
    public var nextActionAt: Int?
    public var scheduledAutomationId: String?
    public var roundBaselineTimestampMs: Int64
    public var roundStartedAt: Int?
    public var switchStep: Int
    public var consecutiveFailures: Int
    public var statusReason: String?
    public var createdAt: Int
    public var updatedAt: Int

    public init(
        id: String,
        threadId: String,
        threadTitle: String,
        prompt: String,
        participantAccountIds: [String],
        triggerMode: CodexRelayTriggerMode = .onLimitOnly,
        maxRounds: Int = 6,
        keepAwake: Bool = true,
        phase: CodexRelayPhase = .scheduled,
        completedRounds: Int = 0,
        currentAccountId: String? = nil,
        nextAccountId: String? = nil,
        nextActionAt: Int? = nil,
        scheduledAutomationId: String? = nil,
        roundBaselineTimestampMs: Int64 = 0,
        roundStartedAt: Int? = nil,
        switchStep: Int = 0,
        consecutiveFailures: Int = 0,
        statusReason: String? = nil,
        createdAt: Int = 0,
        updatedAt: Int = 0
    ) {
        self.id = id
        self.threadId = threadId
        self.threadTitle = threadTitle
        self.prompt = prompt
        self.participantAccountIds = participantAccountIds.map { $0.lowercased() }
        self.triggerMode = triggerMode
        self.maxRounds = maxRounds == 0 ? 0 : max(1, min(50, maxRounds))
        self.keepAwake = keepAwake
        self.phase = phase
        self.completedRounds = max(0, completedRounds)
        self.currentAccountId = currentAccountId?.lowercased()
        self.nextAccountId = nextAccountId?.lowercased()
        self.nextActionAt = nextActionAt
        self.scheduledAutomationId = scheduledAutomationId
        self.roundBaselineTimestampMs = roundBaselineTimestampMs
        self.roundStartedAt = roundStartedAt
        self.switchStep = switchStep
        self.consecutiveFailures = consecutiveFailures
        self.statusReason = statusReason
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var isUnlimitedRounds: Bool {
        maxRounds == 0
    }

    public var reachedRoundLimit: Bool {
        maxRounds > 0 && completedRounds >= maxRounds
    }

    public func otherParticipantAccountId(excluding accountId: String?) -> String? {
        let excluded = accountId?.lowercased()
        return participantAccountIds.first { $0.lowercased() != excluded }
    }

    public var managedAutomationId: String {
        if let existing = scheduledAutomationId, CodexResumeAutomation.isValidAutomationId(existing) {
            return existing
        }
        let cleaned = id.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let short = String(cleaned.prefix(16))
        return "\(CodexResumeAutomation.relayManagedIdPrefix)\(short.isEmpty ? "job" : short)"
    }
}

/// 单次续跑任务选择了未登录账号恢复时间时，记录到点前需要自动切号的目标绑定。
public struct CodexSingleSwitchBinding: Codable, Equatable, Identifiable, Sendable {
    public var id: String { automationId }
    public var automationId: String
    public var targetAccountId: String
    public var targetNumber: Int
    public var targetEpoch: Int
    public var createdAt: Int

    public init(
        automationId: String,
        targetAccountId: String,
        targetNumber: Int,
        targetEpoch: Int,
        createdAt: Int
    ) {
        self.automationId = automationId
        self.targetAccountId = targetAccountId.lowercased()
        self.targetNumber = targetNumber
        self.targetEpoch = targetEpoch
        self.createdAt = createdAt
    }
}

public struct CodexRelayPersistentState: Codable, Equatable, Sendable {
    public var version: Int
    public var relayJob: CodexRelayJob?
    public var pendingSingleSwitches: [CodexSingleSwitchBinding]

    public init(
        version: Int = 1,
        relayJob: CodexRelayJob? = nil,
        pendingSingleSwitches: [CodexSingleSwitchBinding] = []
    ) {
        self.version = version
        self.relayJob = relayJob
        self.pendingSingleSwitches = pendingSingleSwitches
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        relayJob = try c.decodeIfPresent(CodexRelayJob.self, forKey: .relayJob)
        pendingSingleSwitches = try c.decodeIfPresent([CodexSingleSwitchBinding].self, forKey: .pendingSingleSwitches) ?? []
    }
}

public enum CodexRelayStateStore {
    public static func load(from url: URL = TokeiPaths.codexRelayStateFile()) -> CodexRelayPersistentState {
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(CodexRelayPersistentState.self, from: data),
              state.version == 1 else {
            return CodexRelayPersistentState()
        }
        return state
    }

    public static func save(
        _ state: CodexRelayPersistentState,
        to url: URL = TokeiPaths.codexRelayStateFile()
    ) throws {
        try AtomicFileStore.writePrivateJSON(
            state,
            to: url,
            outputFormatting: [.prettyPrinted, .sortedKeys],
            syncDirectory: true
        )
    }
}

// MARK: - 本地对话状态只读侦测器

public enum CodexThreadTurnState: Equatable, Sendable {
    case idle
    case running
    case completedNormal
    case completedUsageLimit
    case abortedByUser
}

public struct CodexThreadObservation: Equatable, Sendable {
    public var state: CodexThreadTurnState
    public var lastEventTimestampMs: Int64
    public var lastStartedTimestampMs: Int64?
    public var latestFiveHourUsed: Double?
    public var latestFiveHourResetAt: Int?

    public init(
        state: CodexThreadTurnState = .idle,
        lastEventTimestampMs: Int64 = 0,
        lastStartedTimestampMs: Int64? = nil,
        latestFiveHourUsed: Double? = nil,
        latestFiveHourResetAt: Int? = nil
    ) {
        self.state = state
        self.lastEventTimestampMs = lastEventTimestampMs
        self.lastStartedTimestampMs = lastStartedTimestampMs
        self.latestFiveHourUsed = latestFiveHourUsed
        self.latestFiveHourResetAt = latestFiveHourResetAt
    }
}

public enum CodexThreadObserver {
    private static let initialChunkSize = 256 * 1024
    private static let scanChunkSize = 2 * 1024 * 1024
    private static let maxScanBytes = 256 * 1024 * 1024
    private static let maxCarryBytes = 2 * 1024 * 1024
    private static let hotFileWindowSeconds: TimeInterval = 30

    private static let markerTaskStarted = Data("\"task_started\"".utf8)
    private static let markerTaskComplete = Data("\"task_complete\"".utf8)
    private static let markerTurnAborted = Data("\"turn_aborted\"".utf8)
    private static let markerTokenCount = Data("\"token_count\"".utf8)
    private static let inTurnMarkers = [
        Data("\"item_completed\"".utf8),
        Data("\"reasoning\"".utf8),
        Data("\"custom_tool_call\"".utf8),
        Data("\"function_call\"".utf8),
    ]
    private static let usageLimitMarkers = [
        "usage limit",
        "rate limit",
        "quota",
        "too many requests",
        "429",
    ]

    public static func observeThread(
        threadId: String,
        codexHome: URL = TokeiPaths.codexHomeDir()
    ) -> CodexThreadObservation {
        guard let path = rolloutPath(forThreadId: threadId, codexHome: codexHome) else {
            return CodexThreadObservation()
        }
        return observeRolloutFile(URL(fileURLWithPath: path))
    }

    public static func observeRolloutFile(_ fileURL: URL) -> CodexThreadObservation {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return CodexThreadObservation()
        }
        defer { try? handle.close() }

        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize > 0 else { return CodexThreadObservation() }

        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]

        enum LockedLifecycle {
            case running(eventMs: Int64, startedMs: Int64?)
            case aborted(eventMs: Int64)
            case completedNormal(eventMs: Int64)
            case completedUsageLimit(eventMs: Int64)
            case completedUnknownError(eventMs: Int64, errorText: String)
        }

        var lockedLifecycle: LockedLifecycle?
        var lockedTokenCount = false
        var latestUsed: Double?
        var latestReset: Int?
        var sawInTurnActivityInTail = false
        var extraChunksAfterUnknownError = 0

        var cursor = fileSize
        var scannedBytes: UInt64 = 0
        var chunkIndex = 0
        var carry = Data()

        while cursor > 0 && scannedBytes < UInt64(maxScanBytes) {
            let targetSize = UInt64(chunkIndex == 0 ? initialChunkSize : scanChunkSize)
            let remainingBudget = UInt64(maxScanBytes) - scannedBytes
            let readSize = min(cursor, min(targetSize, remainingBudget))
            guard readSize > 0 else { break }

            let readStart = cursor - readSize
            try? handle.seek(toOffset: readStart)
            guard let chunkData = (try? handle.read(upToCount: Int(readSize))), !chunkData.isEmpty else {
                break
            }

            if chunkIndex == 0 && !sawInTurnActivityInTail {
                sawInTurnActivityInTail = inTurnMarkers.contains { chunkData.range(of: $0) != nil }
            }

            var combined: Data
            if carry.isEmpty {
                combined = chunkData
            } else {
                combined = Data(capacity: chunkData.count + carry.count)
                combined.append(chunkData)
                combined.append(carry)
            }

            let linesData: Data
            if readStart > 0 {
                if let nlIdx = combined.firstIndex(of: 0x0A) {
                    let head = combined[combined.startIndex..<nlIdx]
                    carry = head.count <= maxCarryBytes ? Data(head) : Data()
                    linesData = combined[combined.index(after: nlIdx)..<combined.endIndex]
                } else {
                    carry = combined.count <= maxCarryBytes ? combined : Data()
                    cursor = readStart
                    scannedBytes += UInt64(chunkData.count)
                    chunkIndex += 1
                    continue
                }
            } else {
                carry = Data()
                linesData = combined
            }

            // 从后往前扫描本块中的完整行，命中原始字节标记才做 JSON 解析。
            var lineEnd = linesData.endIndex
            while lineEnd > linesData.startIndex {
                let prevNL = linesData[linesData.startIndex..<lineEnd].lastIndex(of: 0x0A)
                let lineStart = prevNL.map { linesData.index(after: $0) } ?? linesData.startIndex
                var trimmedEnd = lineEnd
                if trimmedEnd > lineStart && linesData[linesData.index(before: trimmedEnd)] == 0x0D {
                    trimmedEnd = linesData.index(before: trimmedEnd)
                }

                if trimmedEnd > lineStart {
                    let slice = linesData[lineStart..<trimmedEnd]
                    let hasToken = !lockedTokenCount && slice.range(of: markerTokenCount) != nil
                    let hasLifecycle = lockedLifecycle == nil && (
                        slice.range(of: markerTaskStarted) != nil ||
                        slice.range(of: markerTaskComplete) != nil ||
                        slice.range(of: markerTurnAborted) != nil
                    )

                    if hasToken || hasLifecycle {
                        let lineBytes = Data(slice)
                        if let obj = (try? JSONSerialization.jsonObject(with: lineBytes)) as? [String: Any],
                           obj["type"] as? String == "event_msg",
                           let payload = obj["payload"] as? [String: Any],
                           let payloadType = payload["type"] as? String {
                            let eventMs = parseTimestampMs(
                                obj["timestamp"] as? String,
                                fracFormatter: isoFrac,
                                plainFormatter: isoPlain
                            ) ?? 0

                            switch payloadType {
                            case "token_count" where !lockedTokenCount:
                                if let rateLimits = payload["rate_limits"] as? [String: Any],
                                   let primary = rateLimits["primary"] as? [String: Any] {
                                    if let used = numberDouble(primary["used_percent"]) {
                                        latestUsed = used
                                    }
                                    if let reset = numberInt(primary["resets_at"]), reset > 0 {
                                        latestReset = reset
                                    }
                                    if latestUsed != nil || latestReset != nil {
                                        lockedTokenCount = true
                                    }
                                }
                            case "task_started" where lockedLifecycle == nil:
                                lockedLifecycle = .running(eventMs: eventMs, startedMs: eventMs > 0 ? eventMs : nil)
                            case "turn_aborted" where lockedLifecycle == nil:
                                lockedLifecycle = .aborted(eventMs: eventMs)
                            case "task_complete" where lockedLifecycle == nil:
                                let errorText = extractErrorText(payload["error"])
                                if let errorText {
                                    if isUsageLimitError(errorText, latestFiveHourUsed: nil) {
                                        lockedLifecycle = .completedUsageLimit(eventMs: eventMs)
                                    } else {
                                        lockedLifecycle = .completedUnknownError(eventMs: eventMs, errorText: errorText)
                                    }
                                } else {
                                    lockedLifecycle = .completedNormal(eventMs: eventMs)
                                }
                            default:
                                break
                            }
                        }
                    }
                }

                lineEnd = prevNL ?? linesData.startIndex
            }

            if let lifecycle = lockedLifecycle {
                if lockedTokenCount {
                    break
                }
                if case .completedUnknownError = lifecycle {
                    if extraChunksAfterUnknownError >= 1 {
                        break
                    }
                    // 允许再往前扫 1 块以抓取相邻的 token_count 用于 >= 99.5 兜底判定。
                    extraChunksAfterUnknownError += 1
                } else {
                    break
                }
            }

            cursor = readStart
            scannedBytes += UInt64(chunkData.count)
            chunkIndex += 1
        }

        if let lifecycle = lockedLifecycle {
            switch lifecycle {
            case .running(let eventMs, let startedMs):
                return CodexThreadObservation(
                    state: .running,
                    lastEventTimestampMs: eventMs,
                    lastStartedTimestampMs: startedMs,
                    latestFiveHourUsed: latestUsed,
                    latestFiveHourResetAt: latestReset
                )
            case .aborted(let eventMs):
                return CodexThreadObservation(
                    state: .abortedByUser,
                    lastEventTimestampMs: eventMs,
                    latestFiveHourUsed: latestUsed,
                    latestFiveHourResetAt: latestReset
                )
            case .completedNormal(let eventMs):
                return CodexThreadObservation(
                    state: .completedNormal,
                    lastEventTimestampMs: eventMs,
                    latestFiveHourUsed: latestUsed,
                    latestFiveHourResetAt: latestReset
                )
            case .completedUsageLimit(let eventMs):
                return CodexThreadObservation(
                    state: .completedUsageLimit,
                    lastEventTimestampMs: eventMs,
                    latestFiveHourUsed: latestUsed,
                    latestFiveHourResetAt: latestReset
                )
            case .completedUnknownError(let eventMs, let errorText):
                let state: CodexThreadTurnState = isUsageLimitError(errorText, latestFiveHourUsed: latestUsed)
                    ? .completedUsageLimit
                    : .completedNormal
                return CodexThreadObservation(
                    state: state,
                    lastEventTimestampMs: eventMs,
                    latestFiveHourUsed: latestUsed,
                    latestFiveHourResetAt: latestReset
                )
            }
        }

        // 若全文或 256MB 上限内仍未扫到生命周期事件，但尾部 256KB 有进行中事件且文件 30 秒内刚被写入，则视为仍在运行。
        if sawInTurnActivityInTail,
           let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let mtime = attrs[.modificationDate] as? Date,
           abs(Date().timeIntervalSince(mtime)) <= hotFileWindowSeconds {
            return CodexThreadObservation(
                state: .running,
                lastEventTimestampMs: 0,
                latestFiveHourUsed: latestUsed,
                latestFiveHourResetAt: latestReset
            )
        }

        return CodexThreadObservation(
            state: .idle,
            lastEventTimestampMs: 0,
            latestFiveHourUsed: latestUsed,
            latestFiveHourResetAt: latestReset
        )
    }

    /// 检查除当前接力对话外，本机是否还有其它正在运行的 Codex 对话（忽略崩溃残留的陈旧未闭合记录）。
    public static func hasOtherRunningThreads(
        excluding threadId: String?,
        codexHome: URL = TokeiPaths.codexHomeDir(),
        now: Int = Int(Date().timeIntervalSince1970),
        recentWindowSeconds: Int = 900
    ) -> Bool {
        let dbURL = codexHome.appendingPathComponent("state_5.sqlite")
        guard let db = openReadOnly(dbURL) else { return false }
        defer { sqlite3_close(db) }

        let cutoff = now - max(recentWindowSeconds, 1800)
        let sql: String
        if threadId != nil {
            sql = """
            SELECT id, rollout_path FROM threads
            WHERE archived = 0 AND updated_at >= ?1 AND id != ?2
            ORDER BY updated_at DESC
            LIMIT 8
            """
        } else {
            sql = """
            SELECT id, rollout_path FROM threads
            WHERE archived = 0 AND updated_at >= ?1
            ORDER BY updated_at DESC
            LIMIT 8
            """
        }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(cutoff))
        if let threadId {
            sqlite3_bind_text(stmt, 2, threadId, -1, sqliteTransient)
        }

        let fm = FileManager.default
        let staleCutoff = TimeInterval(now - max(60, recentWindowSeconds))
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let path = columnText(stmt, 1), !path.isEmpty else { continue }
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  let mtime = attrs[.modificationDate] as? Date,
                  mtime.timeIntervalSince1970 >= staleCutoff else {
                continue
            }
            let obs = observeRolloutFile(URL(fileURLWithPath: path))
            if obs.state == .running {
                return true
            }
        }
        return false
    }

    private static func rolloutPath(forThreadId threadId: String, codexHome: URL) -> String? {
        let dbURL = codexHome.appendingPathComponent("state_5.sqlite")
        guard let db = openReadOnly(dbURL) else { return nil }
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        let sql = "SELECT rollout_path FROM threads WHERE id = ?1 LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, threadId, -1, sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let path = columnText(stmt, 0)
        return (path?.isEmpty == false) ? path : nil
    }

    private static func extractErrorText(_ raw: Any?) -> String? {
        if let s = raw as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let dict = raw as? [String: Any] {
            for key in ["message", "error", "code", "type"] {
                if let s = dict[key] as? String {
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }
        return nil
    }

    private static func isUsageLimitError(_ errorText: String?, latestFiveHourUsed: Double?) -> Bool {
        guard let errorText, !errorText.isEmpty else { return false }
        let lower = errorText.lowercased()
        if usageLimitMarkers.contains(where: { lower.contains($0) }) {
            return true
        }
        if let used = latestFiveHourUsed, used >= 99.5 {
            return true
        }
        return false
    }

    public static func parseTimestampMs(
        _ raw: String?,
        fracFormatter: ISO8601DateFormatter? = nil,
        plainFormatter: ISO8601DateFormatter? = nil
    ) -> Int64? {
        guard let raw, !raw.isEmpty else { return nil }
        let isoFrac: ISO8601DateFormatter
        if let fracFormatter {
            isoFrac = fracFormatter
        } else {
            isoFrac = ISO8601DateFormatter()
            isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        }
        if let d = isoFrac.date(from: raw) {
            return Int64((d.timeIntervalSince1970 * 1000.0).rounded())
        }
        let iso: ISO8601DateFormatter
        if let plainFormatter {
            iso = plainFormatter
        } else {
            iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
        }
        if let d = iso.date(from: raw) {
            return Int64((d.timeIntervalSince1970 * 1000.0).rounded())
        }
        return nil
    }

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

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

    private static func numberDouble(_ any: Any?) -> Double? {
        (any as? NSNumber)?.doubleValue
    }

    private static func numberInt(_ any: Any?) -> Int? {
        (any as? NSNumber)?.intValue
    }
}

// MARK: - 纯状态机与选号规划器

public enum CodexRelayNextChoice: Equatable, Sendable {
    case readyNow(accountId: String)
    case waitUntil(accountId: String, triggerEpoch: Int)
    case unavailable(reason: String)
}

public enum CodexRelayEffect: Equatable, Sendable {
    case scheduleAutomation(automationId: String, threadId: String, threadTitle: String, triggerEpoch: Int, prompt: String)
    case cancelAutomation(automationId: String)
    case switchAccount(targetAccountId: String, targetNumber: Int, scheduleAfterEpoch: Int?)
    case requestQuotaRefresh
    case notify(id: String, title: String, body: String)
}

public struct CodexRelayTickDecision: Equatable, Sendable {
    public var job: CodexRelayJob
    public var effects: [CodexRelayEffect]

    public init(job: CodexRelayJob, effects: [CodexRelayEffect]) {
        self.job = job
        self.effects = effects
    }
}

public enum CodexRelayTimelineStatus: String, Equatable, Sendable {
    case done
    case active
    case upcoming
}

public struct CodexRelayTimelineStep: Equatable, Identifiable, Sendable {
    public var id: String
    public var index: Int
    public var accountNumber: Int
    public var timeLabel: String
    public var detail: String
    public var status: CodexRelayTimelineStatus
    public var isProjected: Bool

    public init(
        id: String,
        index: Int,
        accountNumber: Int,
        timeLabel: String,
        detail: String,
        status: CodexRelayTimelineStatus,
        isProjected: Bool
    ) {
        self.id = id
        self.index = index
        self.accountNumber = accountNumber
        self.timeLabel = timeLabel
        self.detail = detail
        self.status = status
        self.isProjected = isProjected
    }
}

public enum CodexRelayPlanner {
    public static let switchLeadSeconds = 75
    public static let triggerGraceSeconds = 180
    public static let maxConsecutiveFailures = 3

    public static func selectNextAccount(
        participants: [String],
        accounts: [CodexRelayAccountReading],
        excluding: String?,
        now: Int
    ) -> CodexRelayNextChoice {
        let wanted = Set(participants.map { $0.lowercased() })
        let excludedNorm = excluding?.lowercased()

        let valid = accounts.filter {
            wanted.contains($0.accountId.lowercased()) && ($0.hasSavedSlice || $0.isSignedIn) && !$0.loginExpired
        }
        guard !valid.isEmpty else {
            return .unavailable(reason: "参与接力的账号登录已失效或尚未保存登录状态，已自动暂停接力。")
        }

        let weeklyAvailable = valid.filter { acct in
            let weekFull = !acct.weekStale && (acct.weekUsed ?? 0) >= 99.5 && (acct.weekResetAt ?? 0) > now
            return !weekFull
        }
        guard !weeklyAvailable.isEmpty else {
            return .unavailable(reason: "参与接力的账号周额度均已用满，已自动暂停接力。")
        }

        let ready = weeklyAvailable.filter { acct in
            if let reset = acct.fiveHourResetAt, reset <= now {
                return true
            }
            if !acct.fiveHourStale, let used = acct.fiveHourUsed, used < 99.0 {
                return true
            }
            return false
        }
        if !ready.isEmpty {
            let best = ready.sorted { a, b in
                let aExcl = a.accountId == excludedNorm ? 1 : 0
                let bExcl = b.accountId == excludedNorm ? 1 : 0
                if aExcl != bExcl { return aExcl < bExcl }
                // 未指定排除账号（如首次开跑）时优先沿用当前登录账号，避免有额度却无谓切号。
                let aSigned = a.isSignedIn ? 0 : 1
                let bSigned = b.isSignedIn ? 0 : 1
                if aSigned != bSigned { return aSigned < bSigned }
                let aUsed = (a.fiveHourResetAt.map { $0 <= now } == true) ? 0.0 : (a.fiveHourUsed ?? 100.0)
                let bUsed = (b.fiveHourResetAt.map { $0 <= now } == true) ? 0.0 : (b.fiveHourUsed ?? 100.0)
                if aUsed != bUsed { return aUsed < bUsed }
                return a.number < b.number
            }.first!
            return .readyNow(accountId: best.accountId)
        }

        let waiting = weeklyAvailable.compactMap { acct -> (acct: CodexRelayAccountReading, reset: Int)? in
            guard let reset = acct.fiveHourResetAt, reset > now else { return nil }
            return (acct, reset)
        }.sorted { a, b in
            if a.reset != b.reset { return a.reset < b.reset }
            return a.acct.number < b.acct.number
        }

        guard let soonest = waiting.first else {
            return .unavailable(reason: "暂未读到各账号的 5 小时重置时间，已自动暂停接力。")
        }
        let triggerEpoch = ((soonest.reset / 60) + 1) * 60
        return .waitUntil(accountId: soonest.acct.accountId, triggerEpoch: triggerEpoch)
    }

    public static func evaluateTick(
        job inputJob: CodexRelayJob,
        observation: CodexThreadObservation,
        otherThreadsBusy: Bool,
        standaloneCLIBusy: Bool,
        desktopRunning: Bool,
        accounts: [CodexRelayAccountReading],
        activeAccountId: String?,
        now: Int
    ) -> CodexRelayTickDecision {
        var job = inputJob
        var effects: [CodexRelayEffect] = []
        let activeNorm = activeAccountId?.lowercased()
        let selfRunning = (observation.state == .running)
        let isBusy = otherThreadsBusy || standaloneCLIBusy || selfRunning
        let automationId = job.managedAutomationId

        func accountNumber(for accountId: String) -> Int {
            accounts.first { $0.accountId == accountId.lowercased() }?.number ?? 1
        }

        func transitionToNextAccount(
            _ choice: CodexRelayNextChoice,
            afterImmediateSwitchLead: Int = 20
        ) {
            if selfRunning {
                job.phase = .running
                job.currentAccountId = activeNorm ?? job.currentAccountId
                job.statusReason = nil
                job.updatedAt = now
                return
            }
            switch choice {
            case .unavailable(let reason):
                job.phase = .stoppedError
                job.statusReason = reason
                job.nextAccountId = nil
                job.nextActionAt = nil
                job.updatedAt = now
                effects.append(.cancelAutomation(automationId: automationId))
                effects.append(.notify(id: "tokei-relay-err-\(job.id)", title: "自动接力已暂停", body: reason))

            case .readyNow(let nextId):
                job.nextAccountId = nextId
                job.statusReason = nil
                job.updatedAt = now
                let needsSwitch = (nextId != activeNorm) || !desktopRunning
                if needsSwitch {
                    if isBusy {
                        job.phase = .waitingIdle
                        job.nextActionAt = now
                    } else {
                        job.phase = .switching
                        job.switchStep = 0
                        job.nextActionAt = now
                        effects.append(.switchAccount(
                            targetAccountId: nextId,
                            targetNumber: accountNumber(for: nextId),
                            scheduleAfterEpoch: nil
                        ))
                    }
                } else {
                    let triggerEpoch = CodexResumeAutomation.nextWholeMinuteEpoch(after: now, minimumLeadSeconds: afterImmediateSwitchLead)
                    job.phase = .scheduled
                    job.currentAccountId = nextId
                    job.nextActionAt = triggerEpoch
                    job.scheduledAutomationId = automationId
                    effects.append(.scheduleAutomation(
                        automationId: automationId,
                        threadId: job.threadId,
                        threadTitle: job.threadTitle,
                        triggerEpoch: triggerEpoch,
                        prompt: job.prompt
                    ))
                }

            case .waitUntil(let nextId, let triggerEpoch):
                job.nextAccountId = nextId
                job.nextActionAt = triggerEpoch
                job.statusReason = nil
                job.updatedAt = now
                if now >= triggerEpoch - switchLeadSeconds {
                    let needsSwitch = (nextId != activeNorm) || !desktopRunning
                    if needsSwitch {
                        if isBusy {
                            job.phase = .waitingIdle
                        } else {
                            job.phase = .switching
                            job.switchStep = 0
                            effects.append(.switchAccount(
                                targetAccountId: nextId,
                                targetNumber: accountNumber(for: nextId),
                                scheduleAfterEpoch: triggerEpoch
                            ))
                        }
                    } else {
                        job.phase = .scheduled
                        job.currentAccountId = nextId
                        job.scheduledAutomationId = automationId
                        effects.append(.scheduleAutomation(
                            automationId: automationId,
                            threadId: job.threadId,
                            threadTitle: job.threadTitle,
                            triggerEpoch: triggerEpoch,
                            prompt: job.prompt
                        ))
                    }
                } else {
                    job.phase = .waitingQuota
                }
            }
        }

        switch job.phase {
        case .scheduled:
            let hasNewStart = (observation.lastStartedTimestampMs.map { $0 > job.roundBaselineTimestampMs } ?? false)
            let hasNewEvent = observation.lastEventTimestampMs > job.roundBaselineTimestampMs && observation.state != .idle
            if selfRunning || hasNewStart || hasNewEvent {
                if let autoId = job.scheduledAutomationId,
                   let scheduledAt = job.nextActionAt {
                    let startedBeforeSchedule = observation.lastStartedTimestampMs.map {
                        $0 < Int64(scheduledAt - 15) * 1000
                    } ?? false
                    if now < scheduledAt - 15 || startedBeforeSchedule {
                        effects.append(.cancelAutomation(automationId: autoId))
                    }
                }
                job.phase = .running
                job.roundStartedAt = now
                job.consecutiveFailures = 0
                job.statusReason = nil
                let activeNow = activeNorm ?? job.currentAccountId
                job.currentAccountId = activeNow
                job.nextAccountId = job.otherParticipantAccountId(excluding: activeNow)
                job.updatedAt = now
                return CodexRelayTickDecision(job: job, effects: effects)
            }
            let targetEpoch = job.nextActionAt ?? now
            let desiredAccount = job.currentAccountId ?? activeNorm

            if let desiredAccount, (desiredAccount != activeNorm || !desktopRunning), now >= targetEpoch - switchLeadSeconds {
                if isBusy {
                    job.phase = .waitingIdle
                    job.nextAccountId = desiredAccount
                    job.updatedAt = now
                } else {
                    job.phase = .switching
                    job.switchStep = 0
                    job.nextAccountId = desiredAccount
                    job.updatedAt = now
                    effects.append(.switchAccount(
                        targetAccountId: desiredAccount,
                        targetNumber: accountNumber(for: desiredAccount),
                        scheduleAfterEpoch: max(targetEpoch, CodexResumeAutomation.nextWholeMinuteEpoch(after: now))
                    ))
                }
                return CodexRelayTickDecision(job: job, effects: effects)
            }

            if now >= targetEpoch + triggerGraceSeconds {
                let nextFailures = job.consecutiveFailures + 1
                job.consecutiveFailures = nextFailures
                job.updatedAt = now
                if nextFailures >= maxConsecutiveFailures {
                    let reason = "连续 \(nextFailures) 次到点未检测到对话启动，已自动暂停接力。"
                    job.phase = .stoppedError
                    job.statusReason = reason
                    effects.append(.cancelAutomation(automationId: automationId))
                    effects.append(.notify(id: "tokei-relay-err-\(job.id)", title: "自动接力已暂停", body: reason))
                } else {
                    let retryEpoch = CodexResumeAutomation.nextWholeMinuteEpoch(after: now, minimumLeadSeconds: 20)
                    job.nextActionAt = retryEpoch
                    if let desiredAccount, (desiredAccount != activeNorm || !desktopRunning) {
                        if isBusy {
                            job.phase = .waitingIdle
                        } else {
                            job.phase = .switching
                            job.switchStep = 0
                            effects.append(.switchAccount(
                                targetAccountId: desiredAccount,
                                targetNumber: accountNumber(for: desiredAccount),
                                scheduleAfterEpoch: retryEpoch
                            ))
                        }
                    } else {
                        job.scheduledAutomationId = automationId
                        effects.append(.scheduleAutomation(
                            automationId: automationId,
                            threadId: job.threadId,
                            threadTitle: job.threadTitle,
                            triggerEpoch: retryEpoch,
                            prompt: job.prompt
                        ))
                    }
                }
            }

        case .running:
            guard observation.lastEventTimestampMs > job.roundBaselineTimestampMs else {
                return CodexRelayTickDecision(job: job, effects: effects)
            }
            switch observation.state {
            case .idle, .running:
                break

            case .abortedByUser:
                let reason = "检测到你手动中断了对话，已自动停止接力。"
                job.roundBaselineTimestampMs = observation.lastEventTimestampMs
                job.phase = .completed
                job.statusReason = reason
                job.nextAccountId = nil
                job.nextActionAt = nil
                job.updatedAt = now
                effects.append(.cancelAutomation(automationId: automationId))
                effects.append(.notify(id: "tokei-relay-done-\(job.id)", title: "自动接力已停止", body: reason))

            case .completedNormal:
                job.completedRounds += 1
                job.roundBaselineTimestampMs = observation.lastEventTimestampMs
                job.consecutiveFailures = 0
                job.updatedAt = now
                if job.triggerMode == .onLimitOnly {
                    let reason = "对话已正常完成（未触发限额），已自动结束接力。"
                    job.phase = .completed
                    job.statusReason = reason
                    job.nextAccountId = nil
                    job.nextActionAt = nil
                    effects.append(.notify(id: "tokei-relay-done-\(job.id)", title: "自动接力已完成", body: reason))
                } else if job.reachedRoundLimit {
                    let reason = "已完成设定的 \(job.maxRounds) 轮接力，自动停止。"
                    job.phase = .completed
                    job.statusReason = reason
                    job.nextAccountId = nil
                    job.nextActionAt = nil
                    effects.append(.notify(id: "tokei-relay-done-\(job.id)", title: "自动接力已完成", body: reason))
                } else {
                    effects.append(.requestQuotaRefresh)
                    let choice = selectNextAccount(
                        participants: job.participantAccountIds,
                        accounts: accounts,
                        excluding: job.currentAccountId,
                        now: now
                    )
                    transitionToNextAccount(choice)
                }

            case .completedUsageLimit:
                job.completedRounds += 1
                job.roundBaselineTimestampMs = observation.lastEventTimestampMs
                job.consecutiveFailures = 0
                job.updatedAt = now
                effects.append(.requestQuotaRefresh)

                if job.reachedRoundLimit {
                    let reason = "已完成设定的 \(job.maxRounds) 轮接力，自动停止。"
                    job.phase = .completed
                    job.statusReason = reason
                    job.nextAccountId = nil
                    job.nextActionAt = nil
                    effects.append(.notify(id: "tokei-relay-done-\(job.id)", title: "自动接力已完成", body: reason))
                } else {
                    // 内存里立即把刚撞限额的账号标成 5h=100%，避免旧缓存误判成还有额度。
                    var adjusted = accounts
                    let exhaustedId = (job.currentAccountId ?? activeNorm)?.lowercased()
                    if let exhaustedId, let idx = adjusted.firstIndex(where: { $0.accountId == exhaustedId }) {
                        adjusted[idx].fiveHourUsed = 100.0
                        adjusted[idx].fiveHourStale = false
                        if let obsReset = observation.latestFiveHourResetAt, obsReset > now {
                            adjusted[idx].fiveHourResetAt = obsReset
                        }
                    }
                    let choice = selectNextAccount(
                        participants: job.participantAccountIds,
                        accounts: adjusted,
                        excluding: exhaustedId,
                        now: now
                    )
                    transitionToNextAccount(choice)
                }
            }

        case .waitingQuota:
            if selfRunning {
                job.phase = .running
                job.currentAccountId = activeNorm ?? job.currentAccountId
                job.statusReason = nil
                job.updatedAt = now
                return CodexRelayTickDecision(job: job, effects: effects)
            }
            let choice = selectNextAccount(
                participants: job.participantAccountIds,
                accounts: accounts,
                excluding: job.currentAccountId,
                now: now
            )
            transitionToNextAccount(choice)

        case .waitingIdle:
            if selfRunning {
                job.phase = .running
                job.currentAccountId = activeNorm ?? job.currentAccountId
                job.statusReason = nil
                job.updatedAt = now
                return CodexRelayTickDecision(job: job, effects: effects)
            }
            guard !isBusy else {
                return CodexRelayTickDecision(job: job, effects: effects)
            }
            guard let targetId = job.nextAccountId ?? job.currentAccountId ?? activeNorm else {
                let reason = "找不到下一个可接力账号，已自动暂停接力。"
                job.phase = .stoppedError
                job.statusReason = reason
                job.updatedAt = now
                effects.append(.notify(id: "tokei-relay-err-\(job.id)", title: "自动接力已暂停", body: reason))
                return CodexRelayTickDecision(job: job, effects: effects)
            }
            if targetId != activeNorm || !desktopRunning {
                job.phase = .switching
                job.switchStep = 0
                job.nextAccountId = targetId
                job.updatedAt = now
                effects.append(.switchAccount(
                    targetAccountId: targetId,
                    targetNumber: accountNumber(for: targetId),
                    scheduleAfterEpoch: job.nextActionAt
                ))
            } else {
                let triggerEpoch = max(
                    job.nextActionAt ?? 0,
                    CodexResumeAutomation.nextWholeMinuteEpoch(after: now, minimumLeadSeconds: 20)
                )
                job.phase = .scheduled
                job.currentAccountId = targetId
                job.nextAccountId = targetId
                job.nextActionAt = triggerEpoch
                job.scheduledAutomationId = automationId
                job.updatedAt = now
                effects.append(.scheduleAutomation(
                    automationId: automationId,
                    threadId: job.threadId,
                    threadTitle: job.threadTitle,
                    triggerEpoch: triggerEpoch,
                    prompt: job.prompt
                ))
            }

        case .switching, .paused, .completed, .stoppedError:
            break
        }

        return CodexRelayTickDecision(job: job, effects: effects)
    }

    /// 按参与账号真实的 5 小时重置窗口推演接力时间线（已知重置时间精确展示，后续窗口标「约 HH:MM」）。
    public static func buildTimeline(
        job: CodexRelayJob,
        accounts: [CodexRelayAccountReading],
        now: Int,
        maxSteps: Int = 4,
        calendar: Calendar = .current
    ) -> [CodexRelayTimelineStep] {
        guard maxSteps > 0 else { return [] }

        let byId = Dictionary(accounts.map { ($0.accountId.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        var orderedParticipants: [CodexRelayAccountReading] = []
        var seen = Set<String>()
        for pid in job.participantAccountIds {
            let key = pid.lowercased()
            if seen.insert(key).inserted, let acct = byId[key] {
                orderedParticipants.append(acct)
            }
        }
        if orderedParticipants.isEmpty {
            orderedParticipants = accounts.sorted { $0.number < $1.number }
        }
        guard !orderedParticipants.isEmpty else { return [] }

        func triggerEpoch(fromReset reset: Int) -> Int {
            ((reset / 60) + 1) * 60
        }

        func formatHHMM(_ epoch: Int) -> String {
            CodexResumeAutomation.hourMinute(forEpoch: epoch, calendar: calendar).hhmm
        }

        func remainPercent(for acct: CodexRelayAccountReading) -> Int? {
            guard !acct.fiveHourStale, let used = acct.fiveHourUsed else { return nil }
            return max(0, Int((100.0 - used).rounded()))
        }

        let fiveHours = 5 * 3600
        var nextWindow: [String: (epoch: Int, isProjected: Bool)] = [:]
        var readyNowIds = Set<String>()
        for acct in orderedParticipants {
            let key = acct.accountId.lowercased()
            let hasFutureReset = (acct.fiveHourResetAt ?? 0) > now
            let isExhausted = !acct.fiveHourStale && (acct.fiveHourUsed ?? 0) >= 99.0 && hasFutureReset
            if hasFutureReset, let r = acct.fiveHourResetAt {
                nextWindow[key] = (triggerEpoch(fromReset: r), false)
                if !isExhausted {
                    readyNowIds.insert(key)
                }
            } else {
                nextWindow[key] = (now, false)
                readyNowIds.insert(key)
            }
        }

        let maxTotalSteps: Int
        if job.maxRounds > 0 {
            let completedPrefix = ((job.phase == .waitingQuota || job.phase == .waitingIdle || job.phase == .switching) && job.completedRounds > 0) ? 1 : 0
            let remainingRounds = max(0, job.maxRounds - job.completedRounds)
            maxTotalSteps = min(maxSteps, completedPrefix + remainingRounds)
        } else {
            maxTotalSteps = maxSteps
        }
        guard maxTotalSteps > 0 else { return [] }

        var steps: [CodexRelayTimelineStep] = []
        var lastAccountKey: String?
        var nextRoundNumber = max(1, job.completedRounds + 1)

        func advanceWindowAfterUse(accountKey: String, startEpoch: Int, consumingKnownReset: Bool) {
            if consumingKnownReset,
               let current = nextWindow[accountKey],
               !current.isProjected,
               current.epoch > now,
               startEpoch < current.epoch {
                return
            }
            let base = max(startEpoch, now)
            nextWindow[accountKey] = (base + fiveHours, true)
        }

        switch job.phase {
        case .running:
            let curKey = (job.currentAccountId ?? orderedParticipants.first?.accountId)?.lowercased()
            if let curKey, let curAcct = orderedParticipants.first(where: { $0.accountId.lowercased() == curKey }) {
                let resetNote = curAcct.fiveHourResetAt.flatMap { $0 > now ? "\(formatHHMM($0)) 重置" : nil }
                let remainNote = remainPercent(for: curAcct).map { "剩 \($0)%" }
                let detailParts = [remainNote, resetNote].compactMap { $0 }
                let detail = detailParts.isEmpty ? "当前运行中" : detailParts.joined(separator: " · ")
                steps.append(CodexRelayTimelineStep(
                    id: "step-\(steps.count)",
                    index: nextRoundNumber,
                    accountNumber: curAcct.number,
                    timeLabel: "运行中",
                    detail: detail,
                    status: .active,
                    isProjected: false
                ))
                nextRoundNumber += 1
                lastAccountKey = curKey
                readyNowIds.remove(curKey)
                advanceWindowAfterUse(accountKey: curKey, startEpoch: now, consumingKnownReset: true)
            }

        case .scheduled:
            let curKey = (job.currentAccountId ?? orderedParticipants.first?.accountId)?.lowercased()
            if let curKey, let curAcct = orderedParticipants.first(where: { $0.accountId.lowercased() == curKey }) {
                let startAt = job.nextActionAt ?? now
                let timeLabel = formatHHMM(startAt)
                let detail: String
                if let reset = curAcct.fiveHourResetAt, reset > startAt {
                    detail = "定时启动 · \(formatHHMM(reset)) 重置"
                } else {
                    detail = "定时启动"
                }
                steps.append(CodexRelayTimelineStep(
                    id: "step-\(steps.count)",
                    index: nextRoundNumber,
                    accountNumber: curAcct.number,
                    timeLabel: timeLabel,
                    detail: detail,
                    status: .active,
                    isProjected: false
                ))
                nextRoundNumber += 1
                lastAccountKey = curKey
                readyNowIds.remove(curKey)
                advanceWindowAfterUse(accountKey: curKey, startEpoch: startAt, consumingKnownReset: true)
            }

        case .waitingQuota, .waitingIdle, .switching:
            if job.completedRounds > 0 {
                let prevKey = (job.currentAccountId ?? orderedParticipants.first?.accountId)?.lowercased()
                if let prevKey, let prevAcct = orderedParticipants.first(where: { $0.accountId.lowercased() == prevKey }) {
                    let detail = prevAcct.fiveHourResetAt.flatMap { $0 > now ? "\(formatHHMM($0)) 重置" : nil } ?? "本轮已结束"
                    steps.append(CodexRelayTimelineStep(
                        id: "step-\(steps.count)",
                        index: job.completedRounds,
                        accountNumber: prevAcct.number,
                        timeLabel: job.triggerMode == .onLimitOnly ? "已用满" : "已完成",
                        detail: detail,
                        status: .done,
                        isProjected: false
                    ))
                    lastAccountKey = prevKey
                    readyNowIds.remove(prevKey)
                    advanceWindowAfterUse(accountKey: prevKey, startEpoch: now, consumingKnownReset: true)
                }
            }
            if steps.count < maxTotalSteps {
                let targetKey = (job.nextAccountId ?? orderedParticipants.first { $0.accountId.lowercased() != lastAccountKey }?.accountId)?.lowercased()
                if let targetKey, let targetAcct = orderedParticipants.first(where: { $0.accountId.lowercased() == targetKey }) {
                    let timeLabel: String
                    let detail: String
                    let startAt: Int
                    let projected: Bool
                    if job.phase == .waitingQuota, let at = job.nextActionAt {
                        timeLabel = formatHHMM(at)
                        detail = "等待切号续跑"
                        startAt = at
                        projected = false
                    } else if job.phase == .waitingIdle {
                        timeLabel = "等空闲"
                        detail = "空闲后切号续跑"
                        startAt = now
                        projected = false
                    } else {
                        timeLabel = "切号中"
                        detail = "正在切换并续跑"
                        startAt = now
                        projected = false
                    }
                    steps.append(CodexRelayTimelineStep(
                        id: "step-\(steps.count)",
                        index: nextRoundNumber,
                        accountNumber: targetAcct.number,
                        timeLabel: timeLabel,
                        detail: detail,
                        status: .active,
                        isProjected: projected
                    ))
                    nextRoundNumber += 1
                    lastAccountKey = targetKey
                    readyNowIds.remove(targetKey)
                    advanceWindowAfterUse(accountKey: targetKey, startEpoch: startAt, consumingKnownReset: false)
                }
            }

        case .paused, .completed, .stoppedError:
            return []
        }

        while steps.count < maxTotalSteps {
            let candidates = orderedParticipants.filter { acct in
                if orderedParticipants.count >= 2, let lastAccountKey {
                    return acct.accountId.lowercased() != lastAccountKey
                }
                return true
            }
            guard !candidates.isEmpty else { break }

            let chosen = candidates.sorted { a, b in
                let aKey = a.accountId.lowercased()
                let bKey = b.accountId.lowercased()
                let aReady = readyNowIds.contains(aKey) ? 0 : 1
                let bReady = readyNowIds.contains(bKey) ? 0 : 1
                if aReady != bReady { return aReady < bReady }
                let aWin = nextWindow[aKey]?.epoch ?? (now + fiveHours)
                let bWin = nextWindow[bKey]?.epoch ?? (now + fiveHours)
                if aWin != bWin { return aWin < bWin }
                return a.number < b.number
            }.first!

            let chosenKey = chosen.accountId.lowercased()
            let isFirstHandoff = steps.count == 1
            let isReadyNow = readyNowIds.contains(chosenKey)

            let stepTimeLabel: String
            let stepDetail: String
            let isProjected: Bool
            let stepStartEpoch: Int

            if isReadyNow {
                stepTimeLabel = "随时可接"
                isProjected = false
                stepStartEpoch = now
                let parts = [
                    remainPercent(for: chosen).map { "剩 \($0)%" },
                    chosen.fiveHourResetAt.flatMap { $0 > now ? "\(formatHHMM($0)) 重置" : nil },
                ].compactMap { $0 }
                stepDetail = parts.isEmpty ? (isFirstHandoff ? "接棒继续" : "恢复后接回") : parts.joined(separator: " · ")
                readyNowIds.remove(chosenKey)
                advanceWindowAfterUse(accountKey: chosenKey, startEpoch: now, consumingKnownReset: true)
            } else {
                let win = nextWindow[chosenKey] ?? (now + fiveHours, true)
                stepStartEpoch = win.epoch
                isProjected = win.isProjected
                let hhmm = formatHHMM(win.epoch)
                stepTimeLabel = isProjected ? "约 \(hhmm)" : hhmm
                if isProjected {
                    stepDetail = "预计 5h 恢复"
                } else {
                    stepDetail = isFirstHandoff ? "5h 恢复后接棒" : "5h 恢复后接回"
                }
                advanceWindowAfterUse(accountKey: chosenKey, startEpoch: stepStartEpoch, consumingKnownReset: false)
            }

            steps.append(CodexRelayTimelineStep(
                id: "step-\(steps.count)",
                index: nextRoundNumber,
                accountNumber: chosen.number,
                timeLabel: stepTimeLabel,
                detail: stepDetail,
                status: .upcoming,
                isProjected: isProjected
            ))
            nextRoundNumber += 1
            lastAccountKey = chosenKey
        }

        if let lastIdx = steps.indices.last {
            if job.maxRounds > 0 && steps[lastIdx].index >= job.maxRounds {
                steps[lastIdx].detail += " · 到达上限收手"
            } else if job.isUnlimitedRounds && steps.count >= maxSteps {
                steps[lastIdx].detail += " · 持续循环"
            }
        }

        return steps
    }
}
