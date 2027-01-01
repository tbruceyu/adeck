import Foundation

/// A single persisted model turn's token usage, captured in real time from
/// agent hooks (such as Cursor's `afterAgentResponse` / `stop` payloads) or
/// headless CLI `stream-json` results when the provider does not write token
/// counts to its on-disk transcript files.
public struct RecordedTokenTurn: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let sourceID: String
    public let sessionID: String
    public let model: String?
    public let timestamp: Date
    public let cwd: String?
    /// Total prompt tokens (uncached + cacheRead + cacheWrite).
    public let inputTokens: UInt64
    /// Total generated output tokens (including reasoning tokens when reported).
    public let outputTokens: UInt64
    public let cacheReadTokens: UInt64
    public let cacheWriteTokens: UInt64
    public let reasoningTokens: UInt64
    public let reportsCache: Bool

    public init(
        id: String,
        sourceID: String,
        sessionID: String,
        model: String?,
        timestamp: Date = Date(),
        cwd: String? = nil,
        inputTokens: UInt64,
        outputTokens: UInt64,
        cacheReadTokens: UInt64 = 0,
        cacheWriteTokens: UInt64 = 0,
        reasoningTokens: UInt64 = 0,
        reportsCache: Bool = false
    ) {
        self.id = id
        self.sourceID = AgentTokenLedger.canonicalSourceID(sourceID)
        self.sessionID = sessionID
        self.model = model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? model?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        self.timestamp = timestamp
        self.cwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.reasoningTokens = reasoningTokens
        self.reportsCache = reportsCache
    }

    public var totalTokens: UInt64 {
        inputTokens + outputTokens
    }

    public var hasData: Bool {
        inputTokens > 0 || outputTokens > 0 || cacheReadTokens > 0 || cacheWriteTokens > 0
    }
}

/// Append-only JSONL ledger of real-time token usage turns captured by Adeck.
///
/// Deduplicates turns by `RecordedTokenTurn.id` (for example, Cursor fires both
/// `afterAgentResponse` and `stop` with the same `generation_id`, and headless
/// `cursor-agent -p` emits a `result` with matching `request_id`). Thread-safe
/// across `AdeckHUD` (`HookServer`) and the main macOS app.
public final class AgentTokenLedger: @unchecked Sendable {
    public static let shared = AgentTokenLedger()

    public static let didUpdateNotification = Notification.Name("dev.adeck.tokenUsageDidUpdate")

    private let fileURL: URL
    private let lock = NSLock()
    private var loaded = false
    private var lastLoadedMtime: Date?
    private var lastLoadedSize: UInt64 = 0
    private var turnsByID: [String: RecordedTokenTurn] = [:]

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
    }

    public static func defaultFileURL() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("Adeck", isDirectory: true)
            .appendingPathComponent("token-usage-ledger.jsonl", isDirectory: false)
    }

    /// Normalizes provider aliases so hook sources and on-disk scanners share
    /// the same canonical id.
    public static func canonicalSourceID(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "cursor-cli", "cursor-agent", "cursor":
            return "cursor"
        case "claude-code", "claude":
            return "claude"
        case "google-antigravity", "agy", "antigravity-cli":
            return "agy"
        case "trae-cli", "traecli":
            return "traecli"
        case "qoder-cli":
            return "qoder"
        case "codybuddycn":
            return "codebuddy"
        case let other:
            return other
        }
    }

    /// Persists a turn if it is new or carries larger/richer token totals than
    /// an earlier turn with the same dedup id. Returns `true` when stored.
    @discardableResult
    public func record(_ turn: RecordedTokenTurn) -> Bool {
        guard turn.hasData, !turn.id.isEmpty, !turn.sessionID.isEmpty else {
            return false
        }

        let didChange: Bool = lock.withLock {
            reloadFromDiskLockedIfNeeded()
            if let existing = turnsByID[turn.id] {
                guard shouldReplace(existing: existing, with: turn) else {
                    return false
                }
            }
            turnsByID[turn.id] = turn
            appendLocked(turn)
            return true
        }

        if didChange {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil)
            }
        }
        return didChange
    }

    /// Extracts and records token usage from a normalized hook payload (such as
    /// Cursor's `afterAgentResponse` or `stop` events). Returns the recorded
    /// turn when valid usage fields were present and added/updated in the ledger.
    @discardableResult
    public func recordHookPayload(
        _ rawJSON: [String: Any],
        now: Date = Date()
    ) -> RecordedTokenTurn? {
        guard let turn = Self.parseHookPayload(rawJSON, now: now) else {
            return nil
        }
        return record(turn) ? turn : nil
    }

    /// Pure parser for hook payloads carrying token counts.
    public static func parseHookPayload(
        _ rawJSON: [String: Any],
        now: Date = Date()
    ) -> RecordedTokenTurn? {
        let inferredSource: String? = {
            if let explicit = nonEmptyString(rawJSON["_source"]) {
                return explicit
            }
            let eventName = nonEmptyString(rawJSON["hook_event_name"]) ?? ""
            if eventName == "afterAgentResponse"
                || nonEmptyString(rawJSON["cursor_version"]) != nil
                || (nonEmptyString(rawJSON["conversation_id"]) != nil
                    && nonEmptyString(rawJSON["generation_id"]) != nil) {
                return "cursor"
            }
            return nil
        }()
        guard let rawSource = inferredSource else { return nil }
        let sourceID = canonicalSourceID(rawSource)
        // Only providers whose transcripts lack token counts (or that emit
        // explicit hook token payloads) should land here; avoid duplicating
        // providers like Claude/Codex whose transcripts already record every
        // turn on disk.
        guard sourceID == "cursor" else { return nil }

        let sessionID = nonEmptyString(rawJSON["conversation_id"])
            ?? nonEmptyString(rawJSON["conversationId"])
            ?? nonEmptyString(rawJSON["session_id"])
            ?? nonEmptyString(rawJSON["sessionId"])
        guard let sessionID else { return nil }

        let usageContainer = (rawJSON["usage"] as? [String: Any]) ?? rawJSON
        let rawInput = uint64(usageContainer, "input_tokens", "inputTokens")
        let rawOutput = uint64(usageContainer, "output_tokens", "outputTokens")
        let cacheRead = uint64(
            usageContainer,
            "cache_read_tokens",
            "cacheReadTokens",
            "cache_read_input_tokens",
            "cacheReadInputTokens"
        )
        let cacheWrite = uint64(
            usageContainer,
            "cache_write_tokens",
            "cacheWriteTokens",
            "cache_creation_input_tokens",
            "cacheCreationInputTokens"
        )
        let reasoning = uint64(usageContainer, "reasoning_tokens", "reasoningTokens") ?? 0

        guard rawInput != nil || rawOutput != nil || cacheRead != nil || cacheWrite != nil else {
            return nil
        }

        let cacheReadVal = cacheRead ?? 0
        let cacheWriteVal = cacheWrite ?? 0
        // Cursor hooks report total `input_tokens` (already inclusive of cache
        // read and cache write). Clamp with `cacheRead + cacheWrite` so total
        // input is never smaller than its cached subset.
        let totalInput = max(rawInput ?? 0, cacheReadVal + cacheWriteVal)
        let totalOutput = rawOutput ?? 0
        guard totalInput > 0 || totalOutput > 0 else { return nil }

        let generationID = nonEmptyString(rawJSON["generation_id"])
            ?? nonEmptyString(rawJSON["generationId"])
            ?? nonEmptyString(rawJSON["request_id"])
            ?? nonEmptyString(rawJSON["requestId"])
        let dedupID: String
        if let generationID {
            dedupID = "\(sourceID):\(sessionID):\(generationID)"
        } else {
            // Without a generation id, avoid double-counting `afterAgentResponse`
            // and `stop` by only recording on terminal `stop` events.
            let eventName = (nonEmptyString(rawJSON["hook_event_name"])
                ?? nonEmptyString(rawJSON["hookEventName"])
                ?? "").lowercased()
            guard eventName == "stop" else { return nil }
            let bucket = Int(now.timeIntervalSince1970)
            dedupID = "\(sourceID):\(sessionID):stop:\(bucket)"
        }

        let model = nonEmptyString(rawJSON["model"])
            ?? nonEmptyString(usageContainer["model"])
        let cwd = nonEmptyString(rawJSON["cwd"])
            ?? nonEmptyString(rawJSON["_adeck_cwd"])
            ?? (rawJSON["workspace_roots"] as? [String])?.first(where: {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            })

        return RecordedTokenTurn(
            id: dedupID,
            sourceID: sourceID,
            sessionID: sessionID,
            model: model,
            timestamp: now,
            cwd: cwd,
            inputTokens: totalInput,
            outputTokens: totalOutput,
            cacheReadTokens: cacheReadVal,
            cacheWriteTokens: cacheWriteVal,
            reasoningTokens: reasoning,
            reportsCache: cacheRead != nil || cacheWrite != nil
        )
    }

    /// Returns all deduplicated turns sorted chronologically.
    public func allTurns() -> [RecordedTokenTurn] {
        lock.withLock {
            reloadFromDiskLockedIfNeeded()
            return turnsByID.values.sorted { lhs, rhs in
                if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
                return lhs.id < rhs.id
            }
        }
    }

    /// Returns all deduplicated turns recorded for a specific session.
    public func turns(sourceID: String, sessionID: String) -> [RecordedTokenTurn] {
        let canonical = Self.canonicalSourceID(sourceID)
        return lock.withLock {
            reloadFromDiskLockedIfNeeded()
            return turnsByID.values
                .filter { $0.sourceID == canonical && $0.sessionID == sessionID }
                .sorted { $0.timestamp < $1.timestamp }
        }
    }

    // MARK: - Private persistence

    private func shouldReplace(existing: RecordedTokenTurn, with candidate: RecordedTokenTurn) -> Bool {
        if candidate.totalTokens > existing.totalTokens { return true }
        if candidate.totalTokens == existing.totalTokens {
            if existing.model == nil, candidate.model != nil { return true }
            if existing.cwd == nil, candidate.cwd != nil { return true }
            if !existing.reportsCache, candidate.reportsCache { return true }
            if candidate.reasoningTokens > existing.reasoningTokens { return true }
        }
        return false
    }

    private func reloadFromDiskLockedIfNeeded() {
        let fm = FileManager.default
        let attrs = try? fm.attributesOfItem(atPath: fileURL.path)
        let mtime = attrs?[.modificationDate] as? Date
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0

        if loaded && mtime == lastLoadedMtime && size == lastLoadedSize {
            return
        }

        loaded = true
        lastLoadedMtime = mtime
        lastLoadedSize = size

        guard let data = try? Data(contentsOf: fileURL),
              let content = String(data: data, encoding: .utf8) else {
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var rebuilt: [String: RecordedTokenTurn] = [:]
        for line in content.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let lineData = line.data(using: .utf8),
                  let turn = try? decoder.decode(RecordedTokenTurn.self, from: lineData) else {
                continue
            }
            if let existing = rebuilt[turn.id] {
                if shouldReplace(existing: existing, with: turn) {
                    rebuilt[turn.id] = turn
                }
            } else {
                rebuilt[turn.id] = turn
            }
        }
        turnsByID = rebuilt
    }

    private func appendLocked(_ turn: RecordedTokenTurn) {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var encoded = try? encoder.encode(turn) else { return }
        encoded.append(0x0A)

        if fm.fileExists(atPath: fileURL.path) {
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: encoded)
            }
        } else {
            try? encoded.write(to: fileURL, options: .atomic)
        }

        if let attrs = try? fm.attributesOfItem(atPath: fileURL.path) {
            lastLoadedMtime = attrs[.modificationDate] as? Date
            lastLoadedSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        }
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let str = value as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func uint64(_ object: [String: Any], _ keys: String...) -> UInt64? {
        for key in keys {
            if let value = object[key] as? UInt64 { return value }
            if let value = object[key] as? Int, value >= 0 { return UInt64(value) }
            if let value = object[key] as? Int64, value >= 0 { return UInt64(value) }
            if let value = object[key] as? NSNumber, value.doubleValue >= 0 {
                return value.uint64Value
            }
            if let value = object[key] as? String, let parsed = UInt64(value) {
                return parsed
            }
        }
        return nil
    }
}
