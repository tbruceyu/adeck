import AdeckCore
import Foundation

/// Session-level token usage: billed input, output, last model, and cache hits.
///
/// `inputTokens` is the total prompt size (uncached + cached). `cachedInputTokens`
/// is the cache-hit subset of that prompt. Providers differ on the wire:
/// Claude/Cursor report Anthropic-native uncached `input_tokens`, while Codex
/// and Gemini report an already-total prompt size.
struct AgentTokenUsage: Equatable, Hashable, Sendable, Codable {
    var inputTokens: UInt64 = 0
    var outputTokens: UInt64 = 0
    var cachedInputTokens: UInt64 = 0
    var cacheWriteTokens: UInt64 = 0
    /// Total prompt tokens (uncached + cached + cache write) for the most recent
    /// single model step, representing current context-window occupancy.
    var lastTurnInputTokens: UInt64 = 0
    /// Cache-hit prompt tokens for the most recent single model step.
    var lastTurnCachedInputTokens: UInt64 = 0
    /// Whether `lastTurnCachedInputTokens` was measured alongside `lastTurnInputTokens`.
    /// False when `lastTurnInputTokens` comes from a context-only store (such as
    /// Cursor's `store.db`) that does not record per-step cache hits.
    var lastTurnMeasuresCache = true
    /// Whether cumulative `inputTokens` may be used as a fallback context size
    /// when `lastTurnInputTokens` is unavailable. Disabled for providers whose
    /// recorded turns sum multiple internal API calls (such as Cursor hooks).
    var allowsCumulativeContextFallback = true
    /// Explicit context window size reported by the provider/transcript when available.
    var contextWindowLimit: UInt64?
    var model: String?
    var reportsCache = false
    var callCount: UInt64 = 0

    init(
        inputTokens: UInt64 = 0,
        outputTokens: UInt64 = 0,
        cachedInputTokens: UInt64 = 0,
        cacheWriteTokens: UInt64 = 0,
        lastTurnInputTokens: UInt64 = 0,
        lastTurnCachedInputTokens: UInt64 = 0,
        lastTurnMeasuresCache: Bool = true,
        allowsCumulativeContextFallback: Bool = true,
        contextWindowLimit: UInt64? = nil,
        model: String? = nil,
        reportsCache: Bool = false,
        callCount: UInt64 = 0
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.lastTurnInputTokens = lastTurnInputTokens
        self.lastTurnCachedInputTokens = lastTurnCachedInputTokens
        self.lastTurnMeasuresCache = lastTurnMeasuresCache
        self.allowsCumulativeContextFallback = allowsCumulativeContextFallback
        self.contextWindowLimit = contextWindowLimit
        self.model = model
        self.reportsCache = reportsCache
        self.callCount = callCount
    }

    enum CodingKeys: String, CodingKey {
        case inputTokens
        case outputTokens
        case cachedInputTokens
        case cacheWriteTokens
        case lastTurnInputTokens
        case lastTurnCachedInputTokens
        case lastTurnMeasuresCache
        case allowsCumulativeContextFallback
        case contextWindowLimit
        case model
        case reportsCache
        case callCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        inputTokens = try c.decodeIfPresent(UInt64.self, forKey: .inputTokens) ?? 0
        outputTokens = try c.decodeIfPresent(UInt64.self, forKey: .outputTokens) ?? 0
        cachedInputTokens = try c.decodeIfPresent(UInt64.self, forKey: .cachedInputTokens) ?? 0
        cacheWriteTokens = try c.decodeIfPresent(UInt64.self, forKey: .cacheWriteTokens) ?? 0
        lastTurnInputTokens = try c.decodeIfPresent(UInt64.self, forKey: .lastTurnInputTokens) ?? 0
        lastTurnCachedInputTokens = try c.decodeIfPresent(UInt64.self, forKey: .lastTurnCachedInputTokens) ?? 0
        lastTurnMeasuresCache = try c.decodeIfPresent(Bool.self, forKey: .lastTurnMeasuresCache) ?? true
        allowsCumulativeContextFallback = try c.decodeIfPresent(Bool.self, forKey: .allowsCumulativeContextFallback) ?? true
        contextWindowLimit = try c.decodeIfPresent(UInt64.self, forKey: .contextWindowLimit)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        reportsCache = try c.decodeIfPresent(Bool.self, forKey: .reportsCache) ?? false
        callCount = try c.decodeIfPresent(UInt64.self, forKey: .callCount) ?? 0
    }

    var totalTokens: UInt64 {
        inputTokens + outputTokens
    }

    /// True when a reliable current context occupancy value is available.
    var hasContextOccupancy: Bool {
        lastTurnInputTokens > 0 || (allowsCumulativeContextFallback && inputTokens > 0)
    }

    /// True when either session totals or live context-window occupancy exist.
    var hasContextData: Bool {
        hasContextOccupancy || hasData
    }

    /// Best-available current context occupancy in tokens (prefers the latest
    /// single-step prompt size over cumulative multi-turn input totals).
    var effectiveContextTokens: UInt64 {
        if lastTurnInputTokens > 0 { return lastTurnInputTokens }
        return allowsCumulativeContextFallback ? inputTokens : 0
    }

    /// Cache-hit token count matching `lastTurnCacheHitPercent`: uses the latest
    /// single step when per-step cache metrics exist, otherwise session totals.
    var effectiveCacheHitTokens: UInt64 {
        if lastTurnInputTokens > 0 && lastTurnMeasuresCache {
            return lastTurnCachedInputTokens
        }
        return cachedInputTokens
    }

    var lastTurnCacheHitPercent: Int? {
        guard reportsCache else { return nil }
        let useLastTurn = lastTurnInputTokens > 0 && lastTurnMeasuresCache
        let denom = useLastTurn ? lastTurnInputTokens : inputTokens
        let numer = useLastTurn ? lastTurnCachedInputTokens : cachedInputTokens
        guard denom > 0 else { return nil }
        return min(100, Int((Double(numer) / Double(denom) * 100).rounded()))
    }

    func resolvedContextWindowLimit(fallbackModel: String? = nil) -> UInt64? {
        if let contextWindowLimit, contextWindowLimit > 0 {
            return contextWindowLimit
        }
        return AgentModelPricing.contextWindowLimit(for: model ?? fallbackModel)
    }

    func contextUsageFraction(fallbackModel: String? = nil) -> Double? {
        guard hasContextOccupancy,
              let limit = resolvedContextWindowLimit(fallbackModel: fallbackModel),
              limit > 0 else {
            return nil
        }
        return min(1.0, max(0.0, Double(effectiveContextTokens) / Double(limit)))
    }

    func contextUsagePercent(fallbackModel: String? = nil) -> Int? {
        guard let fraction = contextUsageFraction(fallbackModel: fallbackModel) else {
            return nil
        }
        return min(100, max(0, Int((fraction * 100).rounded())))
    }

    var estimatedCostUSD: Double? {
        AgentModelPricing.estimateCost(
            model: model,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cacheReadTokens: cachedInputTokens,
            cacheWriteTokens: cacheWriteTokens
        )
    }

    var hasData: Bool {
        callCount > 0 || inputTokens > 0 || outputTokens > 0
    }

    var cacheHitPercent: Int? {
        guard reportsCache, inputTokens > 0 else { return nil }
        return Int((Double(cachedInputTokens) / Double(inputTokens) * 100).rounded())
    }

    /// Compact line for the right-hand session row.
    var compactLine: String {
        var parts: [String] = []
        parts.append(String(format: String(localized: "%@ in"), Self.abbreviate(inputTokens)))
        parts.append(String(format: String(localized: "%@ out"), Self.abbreviate(outputTokens)))
        if let model = shortModel {
            parts.append(model)
        }
        if reportsCache {
            if let percent = cacheHitPercent, cachedInputTokens > 0 {
                parts.append(String(
                    format: String(localized: "%@ cached (%@)"),
                    Self.abbreviate(cachedInputTokens),
                    "\(percent)%"
                ))
            } else {
                parts.append(String(localized: "No cache hits"))
            }
        }
        if let cost = estimatedCostUSD {
            parts.append(AgentModelPricing.formatUSD(cost))
        }
        return parts.joined(separator: " · ")
    }

    var accessibilityLabel: String {
        var parts: [String] = []
        if let model, !model.isEmpty {
            parts.append(String(format: String(localized: "Model %@"), model))
        }
        parts.append(String(format: String(localized: "Input %@ tokens"), Self.exact(inputTokens)))
        parts.append(String(format: String(localized: "Output %@ tokens"), Self.exact(outputTokens)))
        if reportsCache {
            if let percent = cacheHitPercent, cachedInputTokens > 0 {
                parts.append(String(
                    format: String(localized: "Cache hits %@ (%@)"),
                    Self.exact(cachedInputTokens),
                    "\(percent)%"
                ))
            } else {
                parts.append(String(localized: "No cache hits"))
            }
        }
        return parts.joined(separator: ", ")
    }

    var shortModel: String? {
        guard let model, !model.isEmpty else { return nil }
        let leaf = model.split(separator: "/").last.map(String.init) ?? model
        if leaf.count <= 22 { return leaf }
        return String(leaf.prefix(21)) + "…"
    }

    static func abbreviate(_ value: UInt64) -> String {
        if value < 1000 { return String(value) }
        if value < 1_000_000 {
            let scaled = Double(value) / 1000
            return scaled >= 10
                ? String(format: "%.0fk", scaled)
                : String(format: "%.1fk", scaled).replacingOccurrences(of: ".0k", with: "k")
        }
        if value < 1_000_000_000 {
            let scaled = Double(value) / 1_000_000
            return scaled >= 10
                ? String(format: "%.0fM", scaled)
                : String(format: "%.1fM", scaled).replacingOccurrences(of: ".0M", with: "M")
        }
        let scaled = Double(value) / 1_000_000_000
        return scaled >= 10
            ? String(format: "%.0fB", scaled)
            : String(format: "%.1fB", scaled).replacingOccurrences(of: ".0B", with: "B")
    }

    static func formatCount(_ value: UInt64) -> String {
        abbreviate(value)
    }

    static func exact(_ value: UInt64) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }
}

/// One timestamped model-turn usage record extracted from a transcript or the
/// real-time `AgentTokenLedger`, used for time-series and per-model aggregation.
struct TokenUsageTurn: Equatable, Hashable, Sendable, Codable {
    let timestamp: Date
    let model: String?
    let inputTokens: UInt64
    let outputTokens: UInt64
    let cacheReadTokens: UInt64
    let cacheWriteTokens: UInt64
    let callCount: UInt64
    let reportsCache: Bool

    var totalTokens: UInt64 { inputTokens + outputTokens }
}

enum AgentTokenUsageParser {
    private static let maxReadBytes = 8 * 1024 * 1024

    static func parse(record: AgentSessionRecord) -> AgentTokenUsage? {
        if AgentTokenLedger.canonicalSourceID(record.source.id) == "cursor" {
            return parseCursor(
                transcriptPath: record.transcriptPath,
                sessionID: record.id
            )
        }
        if let parsed = parse(path: record.transcriptPath, sourceID: record.source.id),
           parsed.hasData {
            return parsed
        }
        return ledgerUsage(sourceID: record.source.id, sessionID: record.id)
    }

    /// Combines Cursor's billed session totals (from `AgentTokenLedger` hooks or
    /// stream results) with its exact single-step context occupancy and active
    /// window limit persisted in `store.db` (`latestRootBlobId` protobuf field 5).
    static func parseCursor(
        transcriptPath: String,
        sessionID: String,
        ledger: AgentTokenLedger = .shared,
        storeContextOverride: CursorChatStoreReader.ContextUsage? = nil
    ) -> AgentTokenUsage? {
        var usage = parseClaudeLike(path: transcriptPath)
            ?? ledgerUsage(sourceID: "cursor", sessionID: sessionID, ledger: ledger)
            ?? AgentTokenUsage()
        usage.allowsCumulativeContextFallback = false
        usage.lastTurnMeasuresCache = false

        let storeContext = storeContextOverride
            ?? CursorChatStoreReader.loadContextUsage(
                forTranscriptPath: transcriptPath,
                sessionID: sessionID
            )
        if let storeContext {
            if storeContext.usedTokens > 0 {
                usage.lastTurnInputTokens = storeContext.usedTokens
                usage.lastTurnCachedInputTokens = 0
            }
            if storeContext.windowLimit > 0 {
                usage.contextWindowLimit = storeContext.windowLimit
            }
            if (usage.model == nil || usage.model?.isEmpty == true),
               let storeModel = storeContext.lastUsedModel,
               !storeModel.isEmpty {
                usage.model = storeModel
            }
        }
        return usage.hasContextData ? usage : nil
    }

    static func ledgerUsage(
        sourceID: String,
        sessionID: String,
        ledger: AgentTokenLedger = .shared
    ) -> AgentTokenUsage? {
        let canonical = AgentTokenLedger.canonicalSourceID(sourceID)
        let turns = ledger.turns(sourceID: canonical, sessionID: sessionID)
        guard !turns.isEmpty else { return nil }
        let isCursorMultiStepTurn = canonical == "cursor"
        var usage = AgentTokenUsage(
            lastTurnMeasuresCache: !isCursorMultiStepTurn,
            allowsCumulativeContextFallback: !isCursorMultiStepTurn
        )
        for turn in turns {
            usage.inputTokens += turn.inputTokens
            usage.outputTokens += turn.outputTokens
            usage.cachedInputTokens += turn.cacheReadTokens
            usage.cacheWriteTokens += turn.cacheWriteTokens
            // Cursor's `afterAgentResponse` / `stop` hook and `stream-json` result
            // report billed tokens summed across all internal tool-calling steps in
            // a generation (often several times larger than the context window), so
            // never treat a Cursor ledger turn's input total as single-step context.
            if !isCursorMultiStepTurn && turn.inputTokens > 0 {
                usage.lastTurnInputTokens = turn.inputTokens
                usage.lastTurnCachedInputTokens = turn.cacheReadTokens
            }
            if turn.reportsCache { usage.reportsCache = true }
            usage.callCount += 1
            if let model = turn.model, !model.isEmpty {
                usage.model = model
            }
        }
        return usage.hasData ? usage : nil
    }

    static func parse(path: String, sourceID: String) -> AgentTokenUsage? {
        AdeckDaemonAgentClient.parseTokenUsageSync(agentID: sourceID, path: path)
    }

    /// Extracts timestamped per-turn usage from an on-disk transcript via
    /// AdeckDaemon loopback TCP/IP so dashboards attribute tokens accurately.
    static func parseTimestampedTurns(
        path: String,
        sourceID: String,
        fallbackDate: Date
    ) -> [TokenUsageTurn] {
        AdeckDaemonAgentClient.parseTokenUsageTurnsSync(
            agentID: sourceID,
            path: path,
            fallbackDate: fallbackDate
        )
    }

    // MARK: Per-Agent Convenience Entry Points (Delegated to AdeckDaemon TCP/IP API)

    static func parseClaudeLike(path: String) -> AgentTokenUsage? {
        AdeckDaemonAgentClient.parseTokenUsageSync(agentID: "claude", path: path)
    }

    static func parseCodex(path: String) -> AgentTokenUsage? {
        AdeckDaemonAgentClient.parseTokenUsageSync(agentID: "codex", path: path)
    }

    static func parseGemini(path: String) -> AgentTokenUsage? {
        AdeckDaemonAgentClient.parseTokenUsageSync(agentID: "gemini", path: path)
    }

    static func parseAgy(path: String) -> AgentTokenUsage? {
        AdeckDaemonAgentClient.parseTokenUsageSync(agentID: "agy", path: path)
    }

    static func parseOpenCode(path: String) -> AgentTokenUsage? {
        AdeckDaemonAgentClient.parseTokenUsageSync(agentID: "opencode", path: path)
    }

    // MARK: Accumulation

    static func addAnthropicUsage(
        _ raw: [String: Any]?,
        model: String?,
        into usage: inout AgentTokenUsage
    ) {
        guard let raw else { return }
        let uncached = uint64(raw, "input_tokens", "inputTokens") ?? 0
        let output = uint64(raw, "output_tokens", "outputTokens") ?? 0
        let cacheRead = uint64(
            raw,
            "cache_read_input_tokens",
            "cacheReadInputTokens",
            "cached_tokens"
        )
        let cacheCreate = uint64(
            raw,
            "cache_creation_input_tokens",
            "cacheCreationInputTokens"
        ) ?? 0
        guard uncached > 0 || output > 0 || cacheRead != nil || cacheCreate > 0 else { return }
        let stepInput = uncached + (cacheRead ?? 0) + cacheCreate
        usage.inputTokens += stepInput
        usage.outputTokens += output
        usage.cacheWriteTokens += cacheCreate
        if stepInput > 0 {
            usage.lastTurnInputTokens = stepInput
            usage.lastTurnCachedInputTokens = cacheRead ?? 0
        }
        if let cacheRead {
            usage.cachedInputTokens += cacheRead
            usage.reportsCache = true
        }
        usage.callCount += 1
        if let model, !model.isEmpty { usage.model = model }
    }

    static func replaceOpenAIUsage(
        _ raw: [String: Any],
        model: String?,
        into usage: inout AgentTokenUsage
    ) {
        let input = uint64(raw, "input_tokens", "inputTokens", "prompt_tokens") ?? 0
        let output = uint64(raw, "output_tokens", "outputTokens", "completion_tokens") ?? 0
        let reasoning = uint64(raw, "reasoning_output_tokens") ?? 0
        let cached = uint64(raw, "cached_input_tokens", "cachedInputTokens", "cached_tokens")
        let cacheWrite = uint64(raw, "cache_write_input_tokens", "cacheWriteInputTokens") ?? 0
        guard input > 0 || output > 0 || reasoning > 0 || cached != nil else { return }
        usage.inputTokens = input
        usage.outputTokens = output + reasoning
        usage.cacheWriteTokens = cacheWrite
        if let cached {
            usage.cachedInputTokens = cached
            usage.reportsCache = true
        }
        usage.callCount = max(usage.callCount, 1)
        if let model, !model.isEmpty { usage.model = model }
    }

    static func addGeminiUsage(_ raw: [String: Any]?, into usage: inout AgentTokenUsage) {
        guard let raw else { return }
        let input = uint64(raw, "promptTokenCount", "prompt_token_count", "input_tokens") ?? 0
        let output = uint64(raw, "candidatesTokenCount", "candidates_token_count", "output_tokens") ?? 0
        let cached = uint64(raw, "cachedContentTokenCount", "cached_content_token_count")
        guard input > 0 || output > 0 || cached != nil else { return }
        usage.inputTokens += input
        usage.outputTokens += output
        if input > 0 {
            usage.lastTurnInputTokens = input
            usage.lastTurnCachedInputTokens = cached ?? 0
        }
        if let cached {
            usage.cachedInputTokens += cached
            usage.reportsCache = true
        }
        usage.callCount += 1
    }

    static func uint64(_ object: [String: Any], _ keys: String...) -> UInt64? {
        for key in keys {
            if let value = object[key] as? UInt64 { return value }
            if let value = object[key] as? Int, value >= 0 { return UInt64(value) }
            if let value = object[key] as? Int64, value >= 0 { return UInt64(value) }
            if let value = object[key] as? NSNumber, value.doubleValue >= 0 {
                return UInt64(value.uint64Value)
            }
            if let value = object[key] as? String, let parsed = UInt64(value) {
                return parsed
            }
        }
        return nil
    }
}

/// Path + mtime cache so the Agent History list does not re-parse every row
/// on the 3s poll.
final class AgentTokenUsageCache: @unchecked Sendable {
    static let shared = AgentTokenUsageCache()

    private struct Entry {
        let mtime: Date
        let storeBytes: UInt64
        let usage: AgentTokenUsage?
    }

    private var entries: [String: Entry] = [:]
    private let lock = NSLock()
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(
            forName: AgentTokenLedger.didUpdateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidateLedgerBackedEntries()
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func invalidateLedgerBackedEntries() {
        lock.lock()
        entries = entries.filter { !$0.key.hasPrefix("cursor\n") }
        lock.unlock()
    }

    func usage(for record: AgentSessionRecord) -> AgentTokenUsage? {
        let canonical = AgentTokenLedger.canonicalSourceID(record.source.id)
        if canonical == "cursor" {
            let freshness = CursorChatStoreReader.storeFreshness(
                forTranscriptPath: record.transcriptPath,
                sessionID: record.id
            )
            let effectiveMtime = max(record.lastModified, freshness?.latestModified ?? .distantPast)
            let storeBytes = freshness?.totalBytes ?? 0
            let key = "cursor\n\(record.id)\n\(record.transcriptPath)"
            lock.lock()
            if let entry = entries[key],
               entry.mtime == effectiveMtime,
               entry.storeBytes == storeBytes {
                let cached = entry.usage
                lock.unlock()
                return cached
            }
            lock.unlock()

            let parsed = AgentTokenUsageParser.parseCursor(
                transcriptPath: record.transcriptPath,
                sessionID: record.id
            )
            lock.lock()
            entries[key] = Entry(mtime: effectiveMtime, storeBytes: storeBytes, usage: parsed)
            lock.unlock()
            return parsed
        }
        if let parsed = usage(
            path: record.transcriptPath,
            modified: record.lastModified,
            sourceID: record.source.id
        ), parsed.hasData {
            return parsed
        }
        return AgentTokenUsageParser.ledgerUsage(sourceID: record.source.id, sessionID: record.id)
    }

    func usage(path: String, modified: Date, sourceID: String) -> AgentTokenUsage? {
        let key = "\(sourceID)\n\(path)"
        lock.lock()
        if let entry = entries[key], entry.mtime == modified {
            let cached = entry.usage
            lock.unlock()
            return cached
        }
        lock.unlock()

        let parsed = AgentTokenUsageParser.parse(path: path, sourceID: sourceID)

        lock.lock()
        entries[key] = Entry(mtime: modified, storeBytes: 0, usage: parsed)
        lock.unlock()
        return parsed
    }
}
