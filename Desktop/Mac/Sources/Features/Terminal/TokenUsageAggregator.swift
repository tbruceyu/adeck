import AdeckCore
import Foundation
import SQLite3

enum TokenUsageTimeRange: String, CaseIterable, Identifiable, Sendable {
    case today
    case last7Days
    case last30Days
    case allTime

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .today: return String(localized: "Today")
        case .last7Days: return String(localized: "7 Days")
        case .last30Days: return String(localized: "30 Days")
        case .allTime: return String(localized: "All Time")
        }
    }

    func startDate(relativeTo now: Date, calendar: Calendar = .current) -> Date? {
        let startOfToday = calendar.startOfDay(for: now)
        switch self {
        case .today:
            return startOfToday
        case .last7Days:
            return calendar.date(byAdding: .day, value: -6, to: startOfToday)
        case .last30Days:
            return calendar.date(byAdding: .day, value: -29, to: startOfToday)
        case .allTime:
            return nil
        }
    }
}

enum TokenUsageChartMetric: String, CaseIterable, Identifiable, Sendable {
    case tokens
    case cost

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .tokens: return String(localized: "Tokens")
        case .cost: return String(localized: "Cost ($)")
        }
    }
}

/// AdeckDaemon Bot session metadata attached to token usage entries read from
/// the local AdeckDaemon daemon database (`~/.adeck/daemon/state.db`).
struct AdeckDaemonSessionMetadata: Equatable, Sendable {
    let botID: String?
    let botName: String?
    let executorID: String?
    let underlyingCLISessionID: String?
}

extension AgentSource {
    /// Canonical `AgentSource` for AdeckDaemon Bot sessions. Uses the cyan brand
    /// accent matching `AdeckDaemonIcon` and Status Bar AdeckDaemon badges.
    static let adeckDaemon = AgentSource(
        id: "adeck-daemon",
        displayName: "AdeckDaemon",
        colorHex: "#38BDF8"
    )
}

/// One session's extracted turns + metadata used as input to aggregation.
struct TokenUsageSessionInput: Sendable {
    let sessionID: String
    let source: AgentSource
    let title: String
    let directoryPath: String
    let lastModified: Date
    let record: AgentSessionRecord?
    let turns: [TokenUsageTurn]
    let conversationTurnSpans: [SessionTurnSpan]?
    let adeckDaemon: AdeckDaemonSessionMetadata?

    init(
        sessionID: String,
        source: AgentSource,
        title: String,
        directoryPath: String,
        lastModified: Date,
        record: AgentSessionRecord?,
        turns: [TokenUsageTurn],
        conversationTurnSpans: [SessionTurnSpan]? = nil,
        adeckDaemon: AdeckDaemonSessionMetadata? = nil
    ) {
        self.sessionID = sessionID
        self.source = source
        self.title = title
        self.directoryPath = directoryPath
        self.lastModified = lastModified
        self.record = record
        self.turns = turns
        self.conversationTurnSpans = conversationTurnSpans
        self.adeckDaemon = adeckDaemon
    }
}

struct TokenUsageOverview: Equatable, Sendable {
    var inputTokens: UInt64 = 0
    var outputTokens: UInt64 = 0
    var cacheReadTokens: UInt64 = 0
    var cacheWriteTokens: UInt64 = 0
    var reportsCache = false
    var callCount: UInt64 = 0
    var sessionCount: Int = 0
    var estimatedCostUSD: Double = 0
    var hasPricedUsage = false
    var hasUnpricedModels = false

    var totalTokens: UInt64 { inputTokens + outputTokens }

    var cacheHitPercent: Int? {
        guard reportsCache, inputTokens > 0 else { return nil }
        return Int((Double(cacheReadTokens) / Double(inputTokens) * 100).rounded())
    }
}

struct TokenUsageChartSegment: Identifiable, Equatable, Sendable {
    let id: String
    let bucketStart: Date
    let bucketLabel: String
    let source: AgentSource
    let inputTokens: UInt64
    let outputTokens: UInt64
    let estimatedCostUSD: Double

    var totalTokens: UInt64 { inputTokens + outputTokens }
}

struct TokenUsageAgentBreakdown: Identifiable, Equatable, Sendable {
    let source: AgentSource
    let inputTokens: UInt64
    let outputTokens: UInt64
    let cacheReadTokens: UInt64
    let reportsCache: Bool
    let callCount: UInt64
    let sessionCount: Int
    let estimatedCostUSD: Double?
    let share: Double

    var id: String { source.id }
    var totalTokens: UInt64 { inputTokens + outputTokens }

    var cacheHitPercent: Int? {
        guard reportsCache, inputTokens > 0 else { return nil }
        return Int((Double(cacheReadTokens) / Double(inputTokens) * 100).rounded())
    }
}

struct TokenUsageModelBreakdown: Identifiable, Equatable, Sendable {
    let model: String
    let inputTokens: UInt64
    let outputTokens: UInt64
    let cacheReadTokens: UInt64
    let reportsCache: Bool
    let callCount: UInt64
    let estimatedCostUSD: Double?
    let share: Double

    var id: String { model }
    var totalTokens: UInt64 { inputTokens + outputTokens }

    var cacheHitPercent: Int? {
        guard reportsCache, inputTokens > 0 else { return nil }
        return Int((Double(cacheReadTokens) / Double(inputTokens) * 100).rounded())
    }
}

struct TokenUsageSessionSummary: Identifiable, Equatable, Sendable {
    let id: String
    let sessionID: String
    let source: AgentSource
    let title: String
    let directoryPath: String
    let model: String?
    let lastActive: Date
    let inputTokens: UInt64
    let outputTokens: UInt64
    let cacheReadTokens: UInt64
    let reportsCache: Bool
    let callCount: UInt64
    let conversationTurnCount: Int?
    let totalConversationTurnCount: Int?
    let estimatedCostUSD: Double?
    let record: AgentSessionRecord?
    let adeckDaemon: AdeckDaemonSessionMetadata?

    var isAdeckDaemon: Bool {
        adeckDaemon != nil || source.id == AgentSource.adeckDaemon.id
    }

    var totalTokens: UInt64 { inputTokens + outputTokens }

    var cacheHitPercent: Int? {
        guard reportsCache, inputTokens > 0 else { return nil }
        return Int((Double(cacheReadTokens) / Double(inputTokens) * 100).rounded())
    }

    func withConversationTurnCounts(inRange: Int, total: Int) -> TokenUsageSessionSummary {
        TokenUsageSessionSummary(
            id: id,
            sessionID: sessionID,
            source: source,
            title: title,
            directoryPath: directoryPath,
            model: model,
            lastActive: lastActive,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cacheReadTokens: cacheReadTokens,
            reportsCache: reportsCache,
            callCount: callCount,
            conversationTurnCount: inRange,
            totalConversationTurnCount: total,
            estimatedCostUSD: estimatedCostUSD,
            record: record,
            adeckDaemon: adeckDaemon
        )
    }
}

struct TokenUsageReport: Equatable, Sendable {
    let timeRange: TokenUsageTimeRange
    let selectedAgentID: String?
    let overview: TokenUsageOverview
    let chartSegments: [TokenUsageChartSegment]
    let byAgent: [TokenUsageAgentBreakdown]
    let byModel: [TokenUsageModelBreakdown]
    let topSessions: [TokenUsageSessionSummary]
    let availableAgents: [AgentSource]
    let hasCursorSessionsWithoutData: Bool

    static let empty = TokenUsageReport(
        timeRange: .last7Days,
        selectedAgentID: nil,
        overview: TokenUsageOverview(),
        chartSegments: [],
        byAgent: [],
        byModel: [],
        topSessions: [],
        availableAgents: [],
        hasCursorSessionsWithoutData: false
    )
}

/// Persistent `(sourceID, path, mtime)` cache of extracted `TokenUsageTurn`
/// arrays backed by `index.sqlite` (`token_usage_turns`), updating only changed
/// session rows incrementally instead of rewriting a monolithic JSON file.
final class TokenUsageTurnCache: @unchecked Sendable {
    static let shared = TokenUsageTurnCache()

    private struct LegacyCacheEntry: Codable {
        let mtimeInterval: TimeInterval
        let turns: [TokenUsageTurn]
    }

    private struct LegacyDiskPayload: Codable {
        let version: Int
        let entries: [String: LegacyCacheEntry]
    }

    private struct Entry {
        let sourceID: String
        let transcriptPath: String
        let mtimeInterval: TimeInterval
        var turns: [TokenUsageTurn]?
        var encodedTurns: Data?
    }

    private static let legacyCacheVersion = 1
    private let indexDatabase: AdeckIndexDatabase
    private let legacyJSONURL: URL?
    private let lock = NSLock()
    private var loaded = false
    private var entries: [String: Entry] = [:]
    private var dirtyKeys: Set<String> = []

    init(
        indexDatabase: AdeckIndexDatabase = .shared,
        legacyJSONURL: URL? = TokenUsageTurnCache.defaultLegacyCacheURL()
    ) {
        self.indexDatabase = indexDatabase
        self.legacyJSONURL = legacyJSONURL
    }

    /// Only the Release bundle migrates the legacy shared `Adeck/token-usage-turns-v1.json`
    /// file so Debug builds stay strictly isolated and never read or delete Release caches.
    static func defaultLegacyCacheURL(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> URL? {
        let bundleID = AdeckStateDatabase.storageDirectoryName(bundleIdentifier: bundleIdentifier)
        guard bundleID == "dev.adeck.mac" else { return nil }
        let base = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches", isDirectory: true)
        return base
            .appendingPathComponent("Adeck", isDirectory: true)
            .appendingPathComponent("token-usage-turns-v1.json", isDirectory: false)
    }

    func turns(for record: AgentSessionRecord) -> [TokenUsageTurn] {
        guard !record.transcriptPath.isEmpty else { return [] }
        let key = "\(record.source.id)\n\(record.transcriptPath)"
        let mtime = record.lastModified.timeIntervalSince1970

        let cachedResult: (turns: [TokenUsageTurn]?, raw: Data?) = lock.withLock {
            loadDiskLockedIfNeeded()
            guard let entry = entries[key], abs(entry.mtimeInterval - mtime) < 0.001 else {
                return (nil, nil)
            }
            return (entry.turns, entry.encodedTurns)
        }
        if let turns = cachedResult.turns {
            return turns
        }
        if let raw = cachedResult.raw {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let decoded = try? decoder.decode([TokenUsageTurn].self, from: raw) {
                lock.withLock {
                    if var entry = entries[key], abs(entry.mtimeInterval - mtime) < 0.001 {
                        entry.turns = decoded
                        // Drop raw JSON bytes once decoded so we never retain
                        // duplicate representations in memory.
                        entry.encodedTurns = nil
                        entries[key] = entry
                    }
                }
                return decoded
            }
        }

        let parsed = AgentTokenUsageParser.parseTimestampedTurns(
            path: record.transcriptPath,
            sourceID: record.source.id,
            fallbackDate: record.lastModified
        )

        lock.withLock {
            entries[key] = Entry(
                sourceID: record.source.id,
                transcriptPath: record.transcriptPath,
                mtimeInterval: mtime,
                turns: parsed,
                encodedTurns: nil
            )
            dirtyKeys.insert(key)
        }
        return parsed
    }

    /// Async Swift Concurrency prefetch via `actor AdeckDaemonAgentClient.shared.batchQuerySessions`
    /// (`fields: ["usage_turns"]`) with bounded concurrency, coalescing, and Task cancellation.
    func prefetchMissingBatchAsync(for records: [AgentSessionRecord]) async {
        let missing: [AgentSessionRecord] = lock.withLock {
            loadDiskLockedIfNeeded()
            return records.filter { record in
                guard !record.isRemote, !record.transcriptPath.isEmpty else { return false }
                let key = "\(record.source.id)\n\(record.transcriptPath)"
                let mtime = record.lastModified.timeIntervalSince1970
                guard let entry = entries[key],
                      abs(entry.mtimeInterval - mtime) < 0.001 else {
                    return true
                }
                return false
            }
        }
        guard missing.count >= 2 else { return }

        let batchItems = missing.map { record in
            AdeckDaemonAgentClient.BatchSessionItem(
                key: "\(record.source.id)\n\(record.transcriptPath)",
                agentID: record.source.id,
                path: record.transcriptPath,
                fallbackDate: record.lastModified
            )
        }
        guard let results = try? await AdeckDaemonAgentClient.shared.batchQuerySessions(
            items: batchItems,
            fields: [.usageTurns]
        ) else {
            return
        }
        let byKey = Dictionary(
            uniqueKeysWithValues: missing.map { ("\($0.source.id)\n\($0.transcriptPath)", $0) }
        )
        lock.withLock {
            for entry in results {
                guard let record = byKey[entry.key] else { continue }
                let turns = entry.usageTurns?.map { $0.toTokenUsageTurn() } ?? []
                entries[entry.key] = Entry(
                    sourceID: record.source.id,
                    transcriptPath: record.transcriptPath,
                    mtimeInterval: record.lastModified.timeIntervalSince1970,
                    turns: turns,
                    encodedTurns: nil
                )
                dirtyKeys.insert(entry.key)
            }
        }
    }

    /// Prefetches uncached sessions in chunks via AdeckDaemon's `/v1/agent-core/sessions/batch`
    /// endpoint (`fields: ["usage_turns"]`) to eliminate N+1 requests when aggregating
    /// multi-session token usage dashboards.
    func prefetchMissingBatch(for records: [AgentSessionRecord]) {
        let missing: [AgentSessionRecord] = lock.withLock {
            loadDiskLockedIfNeeded()
            return records.filter { record in
                guard !record.isRemote, !record.transcriptPath.isEmpty else { return false }
                let key = "\(record.source.id)\n\(record.transcriptPath)"
                let mtime = record.lastModified.timeIntervalSince1970
                guard let entry = entries[key],
                      abs(entry.mtimeInterval - mtime) < 0.001 else {
                    return true
                }
                return false
            }
        }
        guard missing.count >= 2 else { return }

        struct BatchEnvelope: Decodable {
            let results: [AdeckDaemonAgentClient.BatchSessionEntry]
        }
        let chunkSize = 128
        for start in stride(from: 0, to: missing.count, by: chunkSize) {
            let slice = Array(missing[start..<min(start + chunkSize, missing.count)])
            let payloadItems: [[String: Any]] = slice.map { record in
                [
                    "key": "\(record.source.id)\n\(record.transcriptPath)",
                    "agent_id": record.source.id,
                    "path": record.transcriptPath,
                    "fallback_epoch_secs": record.lastModified.timeIntervalSince1970,
                ]
            }
            guard let env = AdeckDaemonLoopbackTransport.decodeSync(
                BatchEnvelope.self,
                path: "/v1/agent-core/sessions/batch",
                bodyObject: [
                    "items": payloadItems,
                    "fields": ["usage_turns"],
                ],
                timeout: 30
            ) else {
                continue
            }
            let byKey = Dictionary(
                uniqueKeysWithValues: slice.map { ("\($0.source.id)\n\($0.transcriptPath)", $0) }
            )
            lock.withLock {
                for entry in env.results {
                    guard let record = byKey[entry.key] else { continue }
                    let turns = entry.usageTurns?.map { $0.toTokenUsageTurn() } ?? []
                    entries[entry.key] = Entry(
                        sourceID: record.source.id,
                        transcriptPath: record.transcriptPath,
                        mtimeInterval: record.lastModified.timeIntervalSince1970,
                        turns: turns,
                        encodedTurns: nil
                    )
                    dirtyKeys.insert(entry.key)
                }
            }
        }
    }

    func flushIfDirty() {
        let dirtyBatch: [Entry] = lock.withLock {
            guard !dirtyKeys.isEmpty else { return [] }
            let keys = dirtyKeys
            dirtyKeys.removeAll(keepingCapacity: true)
            return keys.compactMap { entries[$0] }
        }
        guard !dirtyBatch.isEmpty else { return }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var rows: [AdeckIndexDatabase.TokenUsageTurnRow] = []
        rows.reserveCapacity(dirtyBatch.count)
        for entry in dirtyBatch {
            let data: Data?
            if let existing = entry.encodedTurns {
                data = existing
            } else if let turns = entry.turns {
                data = try? encoder.encode(turns)
            } else {
                data = nil
            }
            guard let data else { continue }
            rows.append(AdeckIndexDatabase.TokenUsageTurnRow(
                sourceID: entry.sourceID,
                transcriptPath: entry.transcriptPath,
                mtime: entry.mtimeInterval,
                turnsJSON: data
            ))
        }
        indexDatabase.upsertTokenUsageTurns(rows)
        lock.withLock {
            for entry in dirtyBatch {
                let key = "\(entry.sourceID)\n\(entry.transcriptPath)"
                if var current = entries[key], current.turns != nil {
                    current.encodedTurns = nil
                    entries[key] = current
                }
            }
        }
    }

    /// Flushes any dirty entries to SQLite and drops in-memory cached entries
    /// under memory pressure; SQLite remains the canonical cache for reloads.
    func evictCleanDecodedEntries() {
        flushIfDirty()
        lock.withLock {
            guard dirtyKeys.isEmpty else { return }
            entries.removeAll(keepingCapacity: false)
            loaded = false
        }
    }

    var inMemoryEntryStatsForTesting: (count: Int, encodedCount: Int) {
        lock.withLock {
            let encodedCount = entries.values.reduce(into: 0) { count, entry in
                if entry.encodedTurns != nil { count += 1 }
            }
            return (entries.count, encodedCount)
        }
    }

    private func loadDiskLockedIfNeeded() {
        guard !loaded else { return }
        loaded = true

        let stored = indexDatabase.loadAllTokenUsageTurns()
        for (key, value) in stored {
            let parts = key.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            entries[key] = Entry(
                sourceID: String(parts[0]),
                transcriptPath: String(parts[1]),
                mtimeInterval: value.mtime,
                turns: nil,
                encodedTurns: value.turnsJSON
            )
        }

        // One-time migration from the legacy 3MB monolithic JSON cache file.
        guard let legacyJSONURL,
              FileManager.default.fileExists(atPath: legacyJSONURL.path) else {
            return
        }
        guard let data = try? Data(contentsOf: legacyJSONURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(LegacyDiskPayload.self, from: data),
              payload.version == Self.legacyCacheVersion else {
            try? FileManager.default.removeItem(at: legacyJSONURL)
            return
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var migratedRows: [AdeckIndexDatabase.TokenUsageTurnRow] = []
        for (key, legacyEntry) in payload.entries where entries[key] == nil {
            let parts = key.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let encoded = try? encoder.encode(legacyEntry.turns) else { continue }
            let sourceID = String(parts[0])
            let path = String(parts[1])
            entries[key] = Entry(
                sourceID: sourceID,
                transcriptPath: path,
                mtimeInterval: legacyEntry.mtimeInterval,
                turns: legacyEntry.turns,
                encodedTurns: encoded
            )
            migratedRows.append(AdeckIndexDatabase.TokenUsageTurnRow(
                sourceID: sourceID,
                transcriptPath: path,
                mtime: legacyEntry.mtimeInterval,
                turnsJSON: encoded
            ))
        }
        if !migratedRows.isEmpty {
            indexDatabase.upsertTokenUsageTurns(migratedRows)
        }
        try? FileManager.default.removeItem(at: legacyJSONURL)
    }
}

/// Persistent `(sourceID, path, mtime)` cache of canonical conversation-turn
/// spans (`SessionTurnSpan`) backed by `index.sqlite` (`session_turn_spans`).
/// Only queried for Top Sessions (<= 50) so dashboard opening stays fast and
/// memory usage remains bounded.
final class TokenUsageSessionTurnCache: @unchecked Sendable {
    static let shared = TokenUsageSessionTurnCache()

    private struct Entry {
        let sourceID: String
        let transcriptPath: String
        let mtimeInterval: TimeInterval
        var spans: [SessionTurnSpan]?
        var encodedSpans: Data?
    }

    private let indexDatabase: AdeckIndexDatabase
    private let lock = NSLock()
    private var loaded = false
    private var entries: [String: Entry] = [:]
    private var dirtyKeys: Set<String> = []

    init(indexDatabase: AdeckIndexDatabase = .shared) {
        self.indexDatabase = indexDatabase
    }

    /// Returns cached conversation-turn spans without reading the transcript
    /// file from disk. Returns `nil` on a cache miss or stale mtime.
    func cachedSpans(for record: AgentSessionRecord) -> [SessionTurnSpan]? {
        guard !record.isRemote, !record.transcriptPath.isEmpty else { return nil }
        let key = "\(record.source.id)\n\(record.transcriptPath)"
        let mtime = record.lastModified.timeIntervalSince1970

        let cachedResult: (spans: [SessionTurnSpan]?, raw: Data?) = lock.withLock {
            loadDiskLockedIfNeeded()
            guard let entry = entries[key], abs(entry.mtimeInterval - mtime) < 0.001 else {
                return (nil, nil)
            }
            return (entry.spans, entry.encodedSpans)
        }
        if let spans = cachedResult.spans {
            return spans
        }
        if let raw = cachedResult.raw {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let decoded = try? decoder.decode([SessionTurnSpan].self, from: raw) {
                lock.withLock {
                    if var entry = entries[key], abs(entry.mtimeInterval - mtime) < 0.001 {
                        entry.spans = decoded
                        entries[key] = entry
                    }
                }
                return decoded
            }
        }
        return nil
    }

    /// Returns canonical conversation-turn spans for `record`, parsing the
    /// transcript via `AgentSessionScanner.conversationData` on a cache miss.
    func spans(for record: AgentSessionRecord) -> [SessionTurnSpan] {
        guard !record.isRemote, !record.transcriptPath.isEmpty else { return [] }
        if let cached = cachedSpans(for: record) {
            return cached
        }

        let data = AgentSessionScanner.conversationData(for: record)
        let parsed = AgentConversationTurnBuilder.turnSpans(
            messages: data.messages,
            turnTimings: data.turnTimings
        )
        let key = "\(record.source.id)\n\(record.transcriptPath)"
        let mtime = record.lastModified.timeIntervalSince1970

        lock.withLock {
            loadDiskLockedIfNeeded()
            entries[key] = Entry(
                sourceID: record.source.id,
                transcriptPath: record.transcriptPath,
                mtimeInterval: mtime,
                spans: parsed,
                encodedSpans: nil
            )
            dirtyKeys.insert(key)
        }
        return parsed
    }

    func flushIfDirty() {
        let dirtyBatch: [Entry] = lock.withLock {
            guard !dirtyKeys.isEmpty else { return [] }
            let keys = dirtyKeys
            dirtyKeys.removeAll(keepingCapacity: true)
            return keys.compactMap { entries[$0] }
        }
        guard !dirtyBatch.isEmpty else { return }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var rows: [AdeckIndexDatabase.SessionTurnSpanRow] = []
        rows.reserveCapacity(dirtyBatch.count)
        for entry in dirtyBatch {
            let data: Data?
            if let existing = entry.encodedSpans {
                data = existing
            } else if let spans = entry.spans {
                data = try? encoder.encode(spans)
            } else {
                data = nil
            }
            guard let data else { continue }
            rows.append(AdeckIndexDatabase.SessionTurnSpanRow(
                sourceID: entry.sourceID,
                transcriptPath: entry.transcriptPath,
                mtime: entry.mtimeInterval,
                spansJSON: data
            ))
        }
        indexDatabase.upsertSessionTurnSpans(rows)
    }

    private func loadDiskLockedIfNeeded() {
        guard !loaded else { return }
        loaded = true

        let stored = indexDatabase.loadAllSessionTurnSpans()
        for (key, value) in stored {
            let parts = key.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            entries[key] = Entry(
                sourceID: String(parts[0]),
                transcriptPath: String(parts[1]),
                mtimeInterval: value.mtime,
                spans: nil,
                encodedSpans: value.spansJSON
            )
        }
    }
}

/// Read-only loader for AdeckDaemon Bot coordinator token usage stored in
/// `~/.adeck/daemon/state.db` (`messages.metadata_json`).
enum AdeckDaemonTokenUsageReader {
    /// Posted whenever a AdeckDaemon turn completes so token dashboards and
    /// global status summaries can refresh without polling timers.
    static let didUpdateNotification = Notification.Name("dev.adeck.mac.adeckDaemon.tokenUsageDidUpdate")

    static func defaultDatabaseURL() -> URL {
        URL(fileURLWithPath: SocketPath.adeckDaemonDataDirectoryPath(), isDirectory: true)
            .appendingPathComponent("state.db", isDirectory: false)
    }

    /// Reads per-turn token usage from the AdeckDaemon SQLite database in
    /// read-only mode so concurrent writes from the Rust daemon are never blocked.
    static func loadSessions(databaseURL: URL = defaultDatabaseURL()) -> [TokenUsageSessionInput] {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            return []
        }

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(databaseURL.path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)

        let sql = """
        SELECT
            s.id,
            s.title,
            s.default_workspace,
            s.default_executor,
            s.coordinator_cli_session_id,
            s.agent_id,
            COALESCE(NULLIF(TRIM(a.title), ''), NULLIF(TRIM(a.name), ''), s.agent_id, '') AS bot_name,
            s.updated_at,
            m.created_at,
            m.metadata_json
        FROM messages m
        JOIN sessions s ON s.id = m.session_id
        LEFT JOIN agents a ON a.id = s.agent_id
        WHERE m.role = 'assistant'
        ORDER BY m.created_at ASC;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        struct SessionAccum {
            let sessionID: String
            let rawTitle: String
            let workspace: String
            let defaultExecutor: String?
            let cliSessionID: String?
            let botID: String?
            let botName: String?
            let updatedAt: Date
            var latestExecutor: String?
            var turns: [TokenUsageTurn] = []
            var turnSpans: [SessionTurnSpan] = []
        }

        let fractionalDateFormatter = ISO8601DateFormatter()
        fractionalDateFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standardDateFormatter = ISO8601DateFormatter()
        standardDateFormatter.formatOptions = [.withInternetDateTime]

        func parseDate(_ raw: String?) -> Date? {
            guard let raw = nonEmptyTrimmed(raw) else { return nil }
            return fractionalDateFormatter.date(from: raw) ?? standardDateFormatter.date(from: raw)
        }

        var sessionsByID: [String: SessionAccum] = [:]
        var sessionOrder: [String] = []

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let sessionID = columnString(stmt, 0), !sessionID.isEmpty else { continue }
            let rawTitle = columnString(stmt, 1)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let workspace = columnString(stmt, 2)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let defaultExecutor = nonEmptyTrimmed(columnString(stmt, 3))
            let cliSessionID = nonEmptyTrimmed(columnString(stmt, 4))
            let botID = nonEmptyTrimmed(columnString(stmt, 5))
            let botName = nonEmptyTrimmed(columnString(stmt, 6))
            let updatedAt = parseDate(columnString(stmt, 7)) ?? .distantPast
            let createdAt = parseDate(columnString(stmt, 8)) ?? updatedAt
            let metadataJSON = columnString(stmt, 9) ?? ""

            var acc: SessionAccum
            if let existing = sessionsByID[sessionID] {
                acc = existing
            } else {
                sessionOrder.append(sessionID)
                acc = SessionAccum(
                    sessionID: sessionID,
                    rawTitle: rawTitle,
                    workspace: workspace,
                    defaultExecutor: defaultExecutor,
                    cliSessionID: cliSessionID,
                    botID: botID,
                    botName: botName,
                    updatedAt: updatedAt
                )
            }

            let spanDate = createdAt == .distantPast ? nil : createdAt
            acc.turnSpans.append(SessionTurnSpan(startedAt: spanDate, endedAt: spanDate))

            if metadataJSON.contains("\"usage\""),
               let data = metadataJSON.data(using: .utf8),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let cli = nonEmptyTrimmed(root["coordinator_cli"] as? String) {
                    acc.latestExecutor = cli
                }
                if let usageDict = root["usage"] as? [String: Any],
                   let turn = parseTurn(from: usageDict, timestamp: createdAt == .distantPast ? Date() : createdAt) {
                    acc.turns.append(turn)
                }
            }

            sessionsByID[sessionID] = acc
        }

        var results: [TokenUsageSessionInput] = []
        results.reserveCapacity(sessionOrder.count)

        for sessionID in sessionOrder {
            guard let acc = sessionsByID[sessionID], !acc.turns.isEmpty else { continue }
            let latestTurnDate = acc.turns.map(\.timestamp).max() ?? .distantPast
            let effectiveLastModified = max(acc.updatedAt, latestTurnDate)
            let shortID = String(sessionID.prefix(8))
            let title: String
            if !acc.rawTitle.isEmpty {
                title = acc.rawTitle
            } else if let botName = acc.botName {
                title = "#\(botName) · \(shortID)"
            } else {
                title = shortID
            }

            results.append(TokenUsageSessionInput(
                sessionID: sessionID,
                source: .adeckDaemon,
                title: title,
                directoryPath: acc.workspace,
                lastModified: effectiveLastModified == .distantPast ? Date() : effectiveLastModified,
                record: nil,
                turns: acc.turns,
                conversationTurnSpans: acc.turnSpans,
                adeckDaemon: AdeckDaemonSessionMetadata(
                    botID: acc.botID,
                    botName: acc.botName,
                    executorID: acc.latestExecutor ?? acc.defaultExecutor,
                    underlyingCLISessionID: acc.cliSessionID
                )
            ))
        }

        return results
    }

    private static func parseTurn(from dict: [String: Any], timestamp: Date) -> TokenUsageTurn? {
        let inputTokens = uint64Value(dict["input_tokens"])
        let outputTokens = uint64Value(dict["output_tokens"])
        guard inputTokens > 0 || outputTokens > 0 else { return nil }

        let cacheReadRaw = dict["cached_input_tokens"] ?? dict["cache_read_tokens"]
        let cacheReadTokens = uint64Value(cacheReadRaw)
        let cacheWriteTokens = uint64Value(dict["cache_write_tokens"])
        let reportsCache = (dict["reports_cache"] as? Bool)
            ?? (cacheReadTokens > 0 || cacheWriteTokens > 0)
        let model = nonEmptyTrimmed(dict["model"] as? String)

        return TokenUsageTurn(
            timestamp: timestamp,
            model: model,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cacheReadTokens: cacheReadTokens,
            cacheWriteTokens: cacheWriteTokens,
            callCount: 1,
            reportsCache: reportsCache
        )
    }

    private static func uint64Value(_ raw: Any?) -> UInt64 {
        switch raw {
        case let value as UInt64:
            return value
        case let value as Int64:
            return value > 0 ? UInt64(value) : 0
        case let value as Int:
            return value > 0 ? UInt64(value) : 0
        case let value as NSNumber:
            let intVal = value.int64Value
            return intVal > 0 ? UInt64(intVal) : 0
        case let value as Double:
            return value > 0 ? UInt64(value) : 0
        default:
            return 0
        }
    }

    private static func columnString(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard let cString = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cString)
    }

    private static func nonEmptyTrimmed(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

enum TokenUsageAggregator {
    /// Async Swift Concurrency variant of `collectInputs` that prefetches uncached
    /// session turn breakdowns through `actor AdeckDaemonAgentClient.shared.batchQuerySessions`
    /// without blocking worker threads on synchronous semaphores.
    static func collectInputsAsync(
        historyRecords: [AgentSessionHistoryRecord]? = nil,
        ledger: AgentTokenLedger = .shared,
        cache: TokenUsageTurnCache = .shared,
        adeckDaemonInputs: [TokenUsageSessionInput]? = nil
    ) async -> [TokenUsageSessionInput] {
        let records = historyRecords ?? AgentSessionScanner.sessionHistory()
        await cache.prefetchMissingBatchAsync(for: records.map(\.record))
        return collectInputs(
            historyRecords: records,
            ledger: ledger,
            cache: cache,
            adeckDaemonInputs: adeckDaemonInputs
        )
    }

    /// Scans all on-disk agent sessions, merges real-time `AgentTokenLedger`
    /// turns (such as Cursor Hooks and headless `cursor-agent -p` streams), and
    /// includes AdeckDaemon Bot sessions from `~/.adeck/daemon/state.db`
    /// while deduplicating any overlapping underlying CLI session IDs.
    static func collectInputs(
        historyRecords: [AgentSessionHistoryRecord]? = nil,
        ledger: AgentTokenLedger = .shared,
        cache: TokenUsageTurnCache = .shared,
        adeckDaemonInputs: [TokenUsageSessionInput]? = nil
    ) -> [TokenUsageSessionInput] {
        let records = historyRecords ?? AgentSessionScanner.sessionHistory()
        let ledgerTurns = ledger.allTurns()
        let ledgerBySession = Dictionary(grouping: ledgerTurns) {
            "\(AgentTokenLedger.canonicalSourceID($0.sourceID))\n\($0.sessionID)"
        }
        let adeckDaemonSessions = adeckDaemonInputs ?? AdeckDaemonTokenUsageReader.loadSessions()
        let adeckDaemonCLISessionIDs = Set(
            adeckDaemonSessions.compactMap {
                $0.adeckDaemon?.underlyingCLISessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
        )

        var consumedLedgerKeys = Set<String>()
        var inputs: [TokenUsageSessionInput] = []
        inputs.reserveCapacity(records.count + ledgerBySession.count + adeckDaemonSessions.count)

        cache.prefetchMissingBatch(for: records.map(\.record))

        for item in records {
            autoreleasepool {
                let record = item.record
                let canonicalSource = AgentTokenLedger.canonicalSourceID(record.source.id)
                let sessionKey = "\(canonicalSource)\n\(record.id)"
                if adeckDaemonCLISessionIDs.contains(record.id) {
                    consumedLedgerKeys.insert(sessionKey)
                    return
                }
                var turns = cache.turns(for: record)
                if turns.isEmpty, let recorded = ledgerBySession[sessionKey] {
                    consumedLedgerKeys.insert(sessionKey)
                    turns = recorded.map {
                        TokenUsageTurn(
                            timestamp: $0.timestamp,
                            model: $0.model,
                            inputTokens: $0.inputTokens,
                            outputTokens: $0.outputTokens,
                            cacheReadTokens: $0.cacheReadTokens,
                            cacheWriteTokens: $0.cacheWriteTokens,
                            callCount: 1,
                            reportsCache: $0.reportsCache
                        )
                    }
                } else if ledgerBySession[sessionKey] != nil {
                    consumedLedgerKeys.insert(sessionKey)
                }

                let latestTurnDate = turns.map(\.timestamp).max()
                inputs.append(TokenUsageSessionInput(
                    sessionID: record.id,
                    source: record.source,
                    title: record.title,
                    directoryPath: item.directoryPath,
                    lastModified: max(record.lastModified, latestTurnDate ?? .distantPast),
                    record: record,
                    turns: turns
                ))
            }
        }

        // Include ledger-only sessions (for example, Cursor runs whose
        // transcript file wasn't created or was outside scanned directories).
        for (key, recorded) in ledgerBySession where !consumedLedgerKeys.contains(key) {
            guard let first = recorded.first else { continue }
            if adeckDaemonCLISessionIDs.contains(first.sessionID) {
                continue
            }
            let source = AgentSessionRecord.source(forSessionSource: first.sourceID)
            let cwd = recorded.compactMap(\.cwd).last ?? ""
            let lastDate = recorded.map(\.timestamp).max() ?? first.timestamp
            let title: String
            if !cwd.isEmpty {
                title = URL(fileURLWithPath: cwd).lastPathComponent
            } else {
                title = String(first.sessionID.prefix(8))
            }
            let turns = recorded.map {
                TokenUsageTurn(
                    timestamp: $0.timestamp,
                    model: $0.model,
                    inputTokens: $0.inputTokens,
                    outputTokens: $0.outputTokens,
                    cacheReadTokens: $0.cacheReadTokens,
                    cacheWriteTokens: $0.cacheWriteTokens,
                    callCount: 1,
                    reportsCache: $0.reportsCache
                )
            }
            inputs.append(TokenUsageSessionInput(
                sessionID: first.sessionID,
                source: source,
                title: title,
                directoryPath: cwd,
                lastModified: lastDate,
                record: nil,
                turns: turns
            ))
        }

        inputs.append(contentsOf: adeckDaemonSessions)

        cache.flushIfDirty()
        return inputs
    }

    static func aggregate(
        inputs: [TokenUsageSessionInput],
        timeRange: TokenUsageTimeRange,
        selectedAgentID: String?,
        now: Date = Date(),
        calendar: Calendar = .current,
        turnCache: TokenUsageSessionTurnCache = .shared
    ) -> TokenUsageReport {
        let rangeStart = timeRange.startDate(relativeTo: now, calendar: calendar)

        // Collect all agents that have either usage data or sessions on disk.
        var agentByID: [String: AgentSource] = [:]
        var hasCursorWithoutData = false
        for input in inputs {
            agentByID[input.source.id] = input.source
            if input.source.id == "cursor", input.turns.isEmpty {
                if rangeStart == nil || input.lastModified >= rangeStart! {
                    hasCursorWithoutData = true
                }
            }
        }
        let availableAgents = agentByID.values.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }

        // Filter turns by time range & agent.
        struct FilteredSession {
            let input: TokenUsageSessionInput
            let turns: [TokenUsageTurn]
        }

        var filteredSessions: [FilteredSession] = []
        var allFilteredDates: [Date] = []

        for input in inputs {
            if let selectedAgentID, input.source.id != selectedAgentID { continue }
            let matchingTurns: [TokenUsageTurn]
            if let rangeStart {
                matchingTurns = input.turns.filter { $0.timestamp >= rangeStart && $0.timestamp <= now.addingTimeInterval(60) }
            } else {
                matchingTurns = input.turns
            }
            guard !matchingTurns.isEmpty else { continue }
            filteredSessions.append(FilteredSession(input: input, turns: matchingTurns))
            for turn in matchingTurns { allFilteredDates.append(turn.timestamp) }
        }

        var overview = TokenUsageOverview()
        overview.sessionCount = filteredSessions.count

        struct AgentAccum {
            let source: AgentSource
            var input: UInt64 = 0
            var output: UInt64 = 0
            var cacheRead: UInt64 = 0
            var reportsCache = false
            var calls: UInt64 = 0
            var sessions = 0
            var cost: Double = 0
            var hasCost = false
        }

        struct ModelAccum {
            var input: UInt64 = 0
            var output: UInt64 = 0
            var cacheRead: UInt64 = 0
            var reportsCache = false
            var calls: UInt64 = 0
            var cost: Double = 0
            var hasCost = false
        }

        var agentMap: [String: AgentAccum] = [:]
        var modelMap: [String: ModelAccum] = [:]
        var sessionSummaries: [(summary: TokenUsageSessionSummary, spans: [SessionTurnSpan]?)] = []

        // Determine time-series bucket granularity.
        let useMonthlyBuckets: Bool = {
            guard timeRange == .allTime,
                  let earliest = allFilteredDates.min(),
                  let latest = allFilteredDates.max() else {
                return false
            }
            return latest.timeIntervalSince(earliest) > 60 * 86_400
        }()

        struct BucketKey: Hashable {
            let start: Date
            let sourceID: String
        }
        struct BucketAccum {
            let start: Date
            let source: AgentSource
            var input: UInt64 = 0
            var output: UInt64 = 0
            var cost: Double = 0
        }
        var bucketMap: [BucketKey: BucketAccum] = [:]

        func bucketStart(for date: Date) -> Date {
            switch timeRange {
            case .today:
                let comps = calendar.dateComponents([.year, .month, .day, .hour], from: date)
                return calendar.date(from: comps) ?? calendar.startOfDay(for: date)
            case .last7Days, .last30Days:
                return calendar.startOfDay(for: date)
            case .allTime:
                if useMonthlyBuckets {
                    let comps = calendar.dateComponents([.year, .month], from: date)
                    return calendar.date(from: comps) ?? calendar.startOfDay(for: date)
                }
                return calendar.startOfDay(for: date)
            }
        }

        let unknownModelLabel = String(localized: "Unknown model")

        for item in filteredSessions {
            let source = item.input.source
            var aAcc = agentMap[source.id] ?? AgentAccum(source: source)
            aAcc.sessions += 1

            var sessInput: UInt64 = 0
            var sessOutput: UInt64 = 0
            var sessCacheRead: UInt64 = 0
            var sessReportsCache = false
            var sessCalls: UInt64 = 0
            var sessCost: Double = 0
            var sessHasCost = false
            var sessModel: String?
            var sessLastActive: Date = .distantPast

            for turn in item.turns {
                let turnCost = AgentModelPricing.estimateCost(
                    model: turn.model,
                    inputTokens: turn.inputTokens,
                    outputTokens: turn.outputTokens,
                    cacheReadTokens: turn.cacheReadTokens,
                    cacheWriteTokens: turn.cacheWriteTokens
                )

                overview.inputTokens += turn.inputTokens
                overview.outputTokens += turn.outputTokens
                overview.cacheReadTokens += turn.cacheReadTokens
                overview.cacheWriteTokens += turn.cacheWriteTokens
                if turn.reportsCache { overview.reportsCache = true }
                overview.callCount += turn.callCount
                if let turnCost {
                    overview.estimatedCostUSD += turnCost
                    overview.hasPricedUsage = true
                } else {
                    overview.hasUnpricedModels = true
                }

                aAcc.input += turn.inputTokens
                aAcc.output += turn.outputTokens
                aAcc.cacheRead += turn.cacheReadTokens
                if turn.reportsCache { aAcc.reportsCache = true }
                aAcc.calls += turn.callCount
                if let turnCost {
                    aAcc.cost += turnCost
                    aAcc.hasCost = true
                }

                let modelKey = turn.model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? turn.model!.trimmingCharacters(in: .whitespacesAndNewlines)
                    : unknownModelLabel
                var mAcc = modelMap[modelKey] ?? ModelAccum()
                mAcc.input += turn.inputTokens
                mAcc.output += turn.outputTokens
                mAcc.cacheRead += turn.cacheReadTokens
                if turn.reportsCache { mAcc.reportsCache = true }
                mAcc.calls += turn.callCount
                if let turnCost {
                    mAcc.cost += turnCost
                    mAcc.hasCost = true
                }
                modelMap[modelKey] = mAcc

                sessInput += turn.inputTokens
                sessOutput += turn.outputTokens
                sessCacheRead += turn.cacheReadTokens
                if turn.reportsCache { sessReportsCache = true }
                sessCalls += turn.callCount
                if let turnCost {
                    sessCost += turnCost
                    sessHasCost = true
                }
                if let m = turn.model, !m.isEmpty { sessModel = m }
                if turn.timestamp > sessLastActive { sessLastActive = turn.timestamp }

                let bStart = bucketStart(for: turn.timestamp)
                let bKey = BucketKey(start: bStart, sourceID: source.id)
                var bAcc = bucketMap[bKey] ?? BucketAccum(start: bStart, source: source)
                bAcc.input += turn.inputTokens
                bAcc.output += turn.outputTokens
                bAcc.cost += turnCost ?? 0
                bucketMap[bKey] = bAcc
            }

            agentMap[source.id] = aAcc
            sessionSummaries.append((
                summary: TokenUsageSessionSummary(
                    id: "\(source.id):\(item.input.sessionID)",
                    sessionID: item.input.sessionID,
                    source: source,
                    title: item.input.title.isEmpty ? String(item.input.sessionID.prefix(8)) : item.input.title,
                    directoryPath: item.input.directoryPath,
                    model: sessModel,
                    lastActive: sessLastActive == .distantPast ? item.input.lastModified : sessLastActive,
                    inputTokens: sessInput,
                    outputTokens: sessOutput,
                    cacheReadTokens: sessCacheRead,
                    reportsCache: sessReportsCache,
                    callCount: sessCalls,
                    conversationTurnCount: nil,
                    totalConversationTurnCount: nil,
                    estimatedCostUSD: sessHasCost ? sessCost : nil,
                    record: item.input.record,
                    adeckDaemon: item.input.adeckDaemon
                ),
                spans: item.input.conversationTurnSpans
            ))
        }

        let totalTokensDouble = Double(max(1, overview.totalTokens))

        let byAgent = agentMap.values
            .map { acc in
                TokenUsageAgentBreakdown(
                    source: acc.source,
                    inputTokens: acc.input,
                    outputTokens: acc.output,
                    cacheReadTokens: acc.cacheRead,
                    reportsCache: acc.reportsCache,
                    callCount: acc.calls,
                    sessionCount: acc.sessions,
                    estimatedCostUSD: acc.hasCost ? acc.cost : nil,
                    share: Double(acc.input + acc.output) / totalTokensDouble
                )
            }
            .sorted { $0.totalTokens > $1.totalTokens }

        let byModel = modelMap
            .map { model, acc in
                TokenUsageModelBreakdown(
                    model: model,
                    inputTokens: acc.input,
                    outputTokens: acc.output,
                    cacheReadTokens: acc.cacheRead,
                    reportsCache: acc.reportsCache,
                    callCount: acc.calls,
                    estimatedCostUSD: acc.hasCost ? acc.cost : nil,
                    share: Double(acc.input + acc.output) / totalTokensDouble
                )
            }
            .sorted { $0.totalTokens > $1.totalTokens }

        let topSessions = sessionSummaries
            .sorted { lhs, rhs in
                if lhs.summary.totalTokens != rhs.summary.totalTokens {
                    return lhs.summary.totalTokens > rhs.summary.totalTokens
                }
                return lhs.summary.lastActive > rhs.summary.lastActive
            }
            .prefix(50)
            .map { entry -> TokenUsageSessionSummary in
                let spans = entry.spans ?? entry.summary.record.flatMap { turnCache.cachedSpans(for: $0) }
                guard let spans else { return entry.summary }
                let counts = countConversationTurns(
                    spans: spans,
                    rangeStart: rangeStart,
                    now: now
                )
                return entry.summary.withConversationTurnCounts(
                    inRange: counts.inRange,
                    total: counts.total
                )
            }

        let chartSegments = buildChartSegments(
            bucketMap: bucketMap.values.map { ($0.start, $0.source, $0.input, $0.output, $0.cost) },
            timeRange: timeRange,
            useMonthlyBuckets: useMonthlyBuckets,
            now: now,
            calendar: calendar
        )

        return TokenUsageReport(
            timeRange: timeRange,
            selectedAgentID: selectedAgentID,
            overview: overview,
            chartSegments: chartSegments,
            byAgent: byAgent,
            byModel: byModel,
            topSessions: topSessions,
            availableAgents: availableAgents,
            hasCursorSessionsWithoutData: hasCursorWithoutData
        )
    }

    /// Counts conversation turns overlapping `[rangeStart, now + 60s]` (or all
    /// turns when `rangeStart == nil`). When a transcript lacks per-message
    /// timestamps, falls back to the total turn count so sessions remain accurate.
    static func countConversationTurns(
        spans: [SessionTurnSpan],
        rangeStart: Date?,
        now: Date
    ) -> (inRange: Int, total: Int) {
        let total = spans.count
        guard total > 0 else { return (0, 0) }
        guard let rangeStart else { return (total, total) }
        let upperBound = now.addingTimeInterval(60)
        let hasAnyTimestamp = spans.contains { $0.startedAt != nil || $0.endedAt != nil }
        guard hasAnyTimestamp else { return (total, total) }
        let inRange = spans.reduce(into: 0) { count, span in
            let start = span.startedAt ?? span.endedAt
            let end = span.endedAt ?? span.startedAt
            guard let start, let end else { return }
            if end >= rangeStart && start <= upperBound {
                count += 1
            }
        }
        // If token usage occurred in this window (for example a long turn whose
        // only recorded timestamp preceded the window boundary), report at least 1.
        return (max(1, inRange), total)
    }

    /// Resolves uncached conversation-turn counts for `report.topSessions`
    /// (at most 50 sessions) and persists any newly parsed spans to SQLite.
    static func enrichTopSessionTurnCounts(
        for report: TokenUsageReport,
        now: Date = Date(),
        calendar: Calendar = .current,
        turnCache: TokenUsageSessionTurnCache = .shared
    ) -> TokenUsageReport {
        let rangeStart = report.timeRange.startDate(relativeTo: now, calendar: calendar)
        var changed = false
        let enriched = report.topSessions.map { session -> TokenUsageSessionSummary in
            guard !Task.isCancelled else { return session }
            guard session.conversationTurnCount == nil,
                  let record = session.record,
                  !record.isRemote,
                  !record.transcriptPath.isEmpty else {
                return session
            }
            let spans = turnCache.spans(for: record)
            let counts = countConversationTurns(
                spans: spans,
                rangeStart: rangeStart,
                now: now
            )
            changed = true
            return session.withConversationTurnCounts(
                inRange: counts.inRange,
                total: counts.total
            )
        }
        turnCache.flushIfDirty()
        guard changed else { return report }
        return TokenUsageReport(
            timeRange: report.timeRange,
            selectedAgentID: report.selectedAgentID,
            overview: report.overview,
            chartSegments: report.chartSegments,
            byAgent: report.byAgent,
            byModel: report.byModel,
            topSessions: enriched,
            availableAgents: report.availableAgents,
            hasCursorSessionsWithoutData: report.hasCursorSessionsWithoutData
        )
    }

    private static func buildChartSegments(
        bucketMap: [(Date, AgentSource, UInt64, UInt64, Double)],
        timeRange: TokenUsageTimeRange,
        useMonthlyBuckets: Bool,
        now: Date,
        calendar: Calendar
    ) -> [TokenUsageChartSegment] {
        let labelFormatter = DateFormatter()
        labelFormatter.locale = Locale.current
        switch timeRange {
        case .today:
            labelFormatter.dateFormat = "HH:00"
        case .last7Days, .last30Days:
            labelFormatter.dateFormat = "MM/dd"
        case .allTime:
            labelFormatter.dateFormat = useMonthlyBuckets ? "yyyy-MM" : "MM/dd"
        }

        // Fill contiguous empty buckets for fixed ranges (7d / 30d / today) so
        // the bar chart timeline has no visual gaps.
        var allDates = Set(bucketMap.map(\.0))
        if let start = timeRange.startDate(relativeTo: now, calendar: calendar) {
            switch timeRange {
            case .today:
                let currentHour = calendar.component(.hour, from: now)
                for hour in 0...currentHour {
                    if let d = calendar.date(byAdding: .hour, value: hour, to: start) {
                        allDates.insert(d)
                    }
                }
            case .last7Days:
                for day in 0..<7 {
                    if let d = calendar.date(byAdding: .day, value: day, to: start) {
                        allDates.insert(d)
                    }
                }
            case .last30Days:
                for day in 0..<30 {
                    if let d = calendar.date(byAdding: .day, value: day, to: start) {
                        allDates.insert(d)
                    }
                }
            case .allTime:
                break
            }
        }

        let sortedDates = allDates.sorted()
        let grouped = Dictionary(grouping: bucketMap, by: \.0)
        var segments: [TokenUsageChartSegment] = []

        for date in sortedDates {
            let label = labelFormatter.string(from: date)
            if let entries = grouped[date], !entries.isEmpty {
                for (_, source, input, output, cost) in entries.sorted(by: { $0.1.id < $1.1.id }) {
                    segments.append(TokenUsageChartSegment(
                        id: "\(Int(date.timeIntervalSince1970)):\(source.id)",
                        bucketStart: date,
                        bucketLabel: label,
                        source: source,
                        inputTokens: input,
                        outputTokens: output,
                        estimatedCostUSD: cost
                    ))
                }
            } else {
                // Zero-height placeholder keeps empty days on the X-axis.
                let placeholderSource = AgentSource(id: "__empty__", displayName: "", colorHex: nil)
                segments.append(TokenUsageChartSegment(
                    id: "\(Int(date.timeIntervalSince1970)):__empty__",
                    bucketStart: date,
                    bucketLabel: label,
                    source: placeholderSource,
                    inputTokens: 0,
                    outputTokens: 0,
                    estimatedCostUSD: 0
                ))
            }
        }

        return segments
    }
}
