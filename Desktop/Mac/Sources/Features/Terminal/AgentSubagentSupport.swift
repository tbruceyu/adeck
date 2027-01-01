import AppKit
import AdeckHUD
import AdeckCore
import Foundation
import SwiftUI

// MARK: - Subagent Tree Model

enum AgentSubagentStatus: String, Equatable, Hashable, Sendable, Codable {
    case running
    case completed
    case stopped
    case failed
}

struct AgentSubagentDiffSummary: Equatable, Hashable, Sendable {
    let fileCount: Int
    let additions: Int
    let deletions: Int

    static let empty = AgentSubagentDiffSummary(fileCount: 0, additions: 0, deletions: 0)

    var hasChanges: Bool {
        fileCount > 0 || additions > 0 || deletions > 0
    }
}

/// Bounded thread-safe cache for per-subagent code diff statistics computed via
/// the canonical `AgentTranscriptDiffParser` + `AgentCodeDiff.mergedByFile` pipeline.
enum AgentSubagentDiffSummaryCache {
    private struct CacheKey: Hashable {
        let sourceID: String
        let path: String
        let mtimeSeconds: Int64
        let fileSize: UInt64
    }

    private static let lock = NSLock()
    private static var cache: [CacheKey: AgentSubagentDiffSummary] = [:]
    private static let maxEntries = 512

    static func summary(
        source: AgentSource,
        id: String,
        transcriptPath: String?
    ) -> AgentSubagentDiffSummary {
        guard let transcriptPath, !transcriptPath.isEmpty else { return .empty }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: transcriptPath) else {
            return .empty
        }
        let mtime = (attrs[.modificationDate] as? Date) ?? .distantPast
        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard fileSize > 0 else { return .empty }

        let key = CacheKey(
            sourceID: source.id,
            path: transcriptPath,
            mtimeSeconds: Int64((mtime.timeIntervalSince1970 * 1000).rounded()),
            fileSize: fileSize
        )

        lock.lock()
        if let cached = cache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let stub = AgentSessionRecord(
            id: id,
            source: source,
            title: id,
            transcriptPath: transcriptPath,
            lastModified: mtime,
            isRunning: false
        )
        let merged = AgentCodeDiff.mergedByFile(AgentTranscriptDiffParser.parse(record: stub))
        var additions = 0
        var deletions = 0
        for diff in merged {
            additions += diff.additions
            deletions += diff.deletions
        }
        let computed = AgentSubagentDiffSummary(
            fileCount: merged.count,
            additions: additions,
            deletions: deletions
        )

        lock.lock()
        if cache.count >= maxEntries {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = computed
        lock.unlock()
        return computed
    }

    /// Loads and merges code diffs across one or more subagent nodes on demand
    /// (called off the main thread when opening `DiffReviewWindowController`).
    static func mergedDiffs(
        for nodes: [AgentSubagentNode],
        fallbackLastModified: Date
    ) -> [AgentCodeDiff] {
        var collected: [AgentCodeDiff] = []
        var seenPaths = Set<String>()
        for node in nodes {
            guard let record = node.makeSessionRecord(fallbackLastModified: fallbackLastModified),
                  seenPaths.insert(record.transcriptPath).inserted else { continue }
            collected.append(contentsOf: AgentTranscriptDiffParser.parse(record: record))
        }
        return AgentCodeDiff.mergedByFile(collected)
    }
}

struct AgentSubagentNode: Identifiable, Equatable, Sendable {
    let id: String
    let parentID: String?
    let depth: Int
    let agentType: String
    let name: String?
    let description: String
    let status: AgentSubagentStatus
    let startedAt: Date?
    let endedAt: Date?
    let lastActivity: Date?
    let inputTokens: UInt64
    let outputTokens: UInt64
    let currentActivity: String?
    let transcriptPath: String?
    let source: AgentSource
    var diffSummary: AgentSubagentDiffSummary = .empty
    var initialPromptPrefix: String? = nil
    var children: [AgentSubagentNode] = []

    var displayName: String {
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedType = agentType.trimmingCharacters(in: .whitespacesAndNewlines)
        let genericTypes: Set<String> = ["agent", "subagent", "general-purpose", "default", ""]
        if !trimmedName.isEmpty {
            if genericTypes.contains(trimmedType.lowercased()) || trimmedName.caseInsensitiveCompare(trimmedType) == .orderedSame {
                return trimmedName
            }
            return "\(trimmedName) · \(trimmedType)"
        }
        return trimmedType.isEmpty ? "Subagent" : trimmedType
    }

    var displaySummary: String {
        let activity = currentActivity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let desc = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if status == .running, !activity.isEmpty {
            return activity
        }
        if !desc.isEmpty {
            return desc
        }
        return activity
    }

    var totalNodeCount: Int {
        1 + children.reduce(0) { $0 + $1.totalNodeCount }
    }

    var runningNodeCount: Int {
        (status == .running ? 1 : 0) + children.reduce(0) { $0 + $1.runningNodeCount }
    }

    var hasRunningDescendant: Bool {
        status == .running || children.contains(where: \.hasRunningDescendant)
    }

    func duration(now: Date = Date()) -> TimeInterval? {
        guard let startedAt else { return nil }
        let end: Date
        if status == .running {
            end = max(now, lastActivity ?? startedAt)
        } else {
            end = endedAt ?? lastActivity ?? startedAt
        }
        let delta = end.timeIntervalSince(startedAt)
        return delta >= 0 ? delta : nil
    }

    func formattedDuration(now: Date = Date()) -> String? {
        guard let seconds = duration(now: now) else { return nil }
        return Self.formatDuration(seconds)
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 {
            return "\(total)s"
        }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m \(secs)s"
    }

    var formattedTokenMetric: String? {
        if outputTokens > 0 {
            return "↓ \(AgentTokenUsage.abbreviate(outputTokens)) tokens"
        }
        if inputTokens > 0 {
            return "↑ \(AgentTokenUsage.abbreviate(inputTokens)) tokens"
        }
        return nil
    }

    /// Build a standalone `AgentSessionRecord` so clicking a subagent opens
    /// its full conversation, tools, and diffs in `AgentSessionDetailView`.
    func makeSessionRecord(fallbackLastModified: Date) -> AgentSessionRecord? {
        guard let transcriptPath, !transcriptPath.isEmpty else { return nil }
        let titleParts = [displayName, displaySummary].filter { !$0.isEmpty }
        let title = titleParts.joined(separator: " — ")
        return AgentSessionRecord(
            id: id,
            source: source,
            title: title.isEmpty ? id : title,
            transcriptPath: transcriptPath,
            lastModified: endedAt ?? lastActivity ?? startedAt ?? fallbackLastModified,
            isRunning: status == .running,
            titleIsSummary: true
        )
    }
}

// MARK: - Codex / TraeCli Rollout Subagent Metadata & Index

struct CodexRolloutSubagentMeta: Equatable, Sendable {
    let threadId: String
    let parentThreadId: String
    let depth: Int
    let agentRole: String?
    let agentNickname: String?

    private static let lock = NSLock()
    private static var cache: [String: CodexRolloutSubagentMeta?] = [:]

    /// Fast first-line prefix inspection (reads at most 8 KiB) so scanning
    /// hundreds of Codex/TraeCli rollouts never touches multi-MB base instructions.
    static func parse(path: String) -> CodexRolloutSubagentMeta? {
        parseResult(path: path).meta
    }

    /// Distinguishes a confirmed non-subagent (`ok == true, meta == nil`) from a
    /// transient AdeckDaemon transport failure (`ok == false`). Transport failures
    /// are never negatively cached so subagents never leak into top-level history
    /// during daemon startup or restart.
    static func parseResult(path: String) -> (ok: Bool, meta: CodexRolloutSubagentMeta?) {
        lock.lock()
        if let cached = cache[path] {
            lock.unlock()
            return (true, cached)
        }
        lock.unlock()

        let result = parseUncachedResult(path: path)
        if result.ok {
            lock.lock()
            if cache.count > 4096 { cache.removeAll(keepingCapacity: true) }
            cache[path] = result.meta
            lock.unlock()
        }
        return result
    }

    static func parseFromFirstLinePrefix(_ prefix: String, fallbackThreadId: String) -> CodexRolloutSubagentMeta? {
        guard let raw = AdeckDaemonAgentClient.parseCodexSubagentMetaPrefixSync(
            prefix,
            fallbackThreadID: fallbackThreadId
        ) else {
            return nil
        }
        return CodexRolloutSubagentMeta(
            threadId: raw.threadId,
            parentThreadId: raw.parentThreadId,
            depth: raw.depth,
            agentRole: raw.agentRole,
            agentNickname: raw.agentNickname
        )
    }

    private static func parseUncachedResult(path: String) -> (ok: Bool, meta: CodexRolloutSubagentMeta?) {
        let fetched = AdeckDaemonAgentClient.parseCodexSubagentMetaResultSync(path: path)
        guard fetched.ok else {
            return (false, nil)
        }
        guard let raw = fetched.meta else {
            return (true, nil)
        }
        return (true, CodexRolloutSubagentMeta(
            threadId: raw.threadId,
            parentThreadId: raw.parentThreadId,
            depth: raw.depth,
            agentRole: raw.agentRole,
            agentNickname: raw.agentNickname
        ))
    }
}

/// Lightweight path helper for deriving the Codex/TraeCli `sessions/` watch
/// directory from a rollout path (pure path math; all directory scanning and
/// subagent indexing live exclusively inside `adeck-daemon`).
enum CodexSubagentIndex {
    /// Derive the `sessions/` root directory from a rollout path like
    /// `~/.codex/sessions/2026/11/04/rollout-....jsonl`.
    static func sessionsRoot(fromRolloutPath path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        let components = url.pathComponents
        if let idx = components.lastIndex(of: "sessions") {
            return NSString.path(withComponents: Array(components[...idx]))
        }
        return url.deletingLastPathComponent().path
    }
}

// MARK: - Subagent Tree Scanner

enum AgentSubagentScanner {
    /// Ultra-lightweight count probe used by sidebar rows while scrolling.
    /// Reads from Adeck's own `index.sqlite` first so scrolling never re-queries
    /// `adeck-daemon` when the session's `lastModified` is unchanged.
    static func quickCount(
        for record: AgentSessionRecord,
        liveSubagents: [SubagentState] = [],
        indexDatabase: AdeckIndexDatabase = .shared
    ) -> Int {
        if record.isRemote {
            return liveSubagents.count
        }
        if !record.transcriptPath.isEmpty,
           let cached = indexDatabase.sessionSubagentCount(
               forPath: record.transcriptPath,
               modified: record.lastModified
           ) {
            return max(cached, liveSubagents.count)
        }
        if let catalog = indexDatabase.loadCatalogSession(
            sourceID: record.source.id,
            sessionID: record.id
        ),
           abs(catalog.lastModified - record.lastModified.timeIntervalSince1970) < 0.001,
           let cached = catalog.subagentCount {
            return max(cached, liveSubagents.count)
        }

        let diskCount: Int
        switch record.source.id {
        case "claude", "cursor", "codex", "traecli", "agy":
            diskCount = AdeckDaemonAgentClient.subagentQuickCountSync(
                agentID: record.source.id,
                parentSessionID: record.id,
                transcriptPath: record.transcriptPath
            )
        default:
            diskCount = 0
        }
        if !record.transcriptPath.isEmpty {
            indexDatabase.setSessionSubagentCount(
                diskCount,
                forPath: record.transcriptPath,
                modified: record.lastModified
            )
        }
        indexDatabase.updateCatalogMetadata(
            sourceID: record.source.id,
            sessionID: record.id,
            lastModified: record.lastModified.timeIntervalSince1970,
            subagentCount: diskCount
        )
        return max(diskCount, liveSubagents.count)
    }

    /// Build the full hierarchical subagent tree for a session across
    /// Claude Code, Codex, TraeCli, Cursor, and Antigravity via `adeck-daemon`'s
    /// canonical `/v1/agent-core/subagents/query` (`discover_tree`) endpoint.
    static func subagentTree(
        for record: AgentSessionRecord,
        liveSubagents: [SubagentState] = []
    ) -> [AgentSubagentNode] {
        guard !record.transcriptPath.isEmpty || !liveSubagents.isEmpty else { return [] }
        if record.isRemote {
            return buildNodesFromLiveOnly(source: record.source, liveSubagents: liveSubagents)
        }

        switch record.source.id {
        case "claude", "cursor", "codex", "traecli", "agy":
            return buildTreeFromDaemon(record: record, liveSubagents: liveSubagents)
        default:
            return buildNodesFromLiveOnly(source: record.source, liveSubagents: liveSubagents)
        }
    }

    /// Subagent directory to watch alongside the main transcript (`FSEventStream`).
    static func watchedSubagentDirectory(for record: AgentSessionRecord) -> String? {
        guard !record.isRemote, !record.transcriptPath.isEmpty else { return nil }
        switch record.source.id {
        case "claude":
            let base = record.transcriptPath.hasSuffix(".jsonl")
                ? String(record.transcriptPath.dropLast(".jsonl".count))
                : record.transcriptPath
            return "\(base)/subagents"
        case "cursor":
            let parentDir = URL(fileURLWithPath: record.transcriptPath).deletingLastPathComponent().path
            return "\(parentDir)/subagents"
        case "codex", "traecli":
            return CodexSubagentIndex.sessionsRoot(fromRolloutPath: record.transcriptPath)
        case "agy":
            if let range = record.transcriptPath.range(of: "/brain/") {
                return String(record.transcriptPath[..<range.lowerBound]) + "/brain"
            }
            return nil
        default:
            return nil
        }
    }

    private static func buildTreeFromDaemon(
        record: AgentSessionRecord,
        liveSubagents: [SubagentState]
    ) -> [AgentSubagentNode] {
        let daemonNodes = AdeckDaemonAgentClient.discoverSubagentNodesSync(
            agentID: record.source.id,
            parentSessionID: record.id,
            transcriptPath: record.transcriptPath
        )

        let normalizeLiveID: (String) -> String = record.source.id == "claude"
            ? stripAgentPrefix
            : { $0 }
        let liveById = Dictionary(
            liveSubagents.map { (normalizeLiveID($0.agentId), $0) },
            uniquingKeysWith: { _, latest in latest }
        )

        var rawById: [String: AgentSubagentNode] = [:]
        rawById.reserveCapacity(daemonNodes.count + liveById.count)

        for raw in daemonNodes {
            let live = liveById[raw.id]
            let status: AgentSubagentStatus
            if let live, live.status != .idle {
                status = .running
            } else {
                switch raw.status {
                case "running": status = .running
                case "stopped": status = .stopped
                case "failed": status = .failed
                default: status = .completed
                }
            }

            let rawStartedAt = raw.startedAtSecs.map { Date(timeIntervalSince1970: $0) }
            let rawLastActivity = raw.lastActivitySecs.map { Date(timeIntervalSince1970: $0) }
            let rawEndedAt = raw.endedAtSecs.map { Date(timeIntervalSince1970: $0) }

            let startedAt = rawStartedAt ?? live?.startTime
            let lastActivity = maxDate(rawLastActivity, live?.lastActivity)
            let endedAt: Date? = status == .running ? nil : (rawEndedAt ?? live?.endedAt ?? lastActivity)

            let description = nonEmpty(raw.description)
                ?? nonEmpty(live?.taskDescription)
                ?? ""
            let currentActivity = formatLiveToolActivity(live) ?? nonEmpty(raw.latestToolActivity)
            let parentID = nonEmpty(raw.parentID)
                ?? nonEmpty(live?.parentAgentId).map(normalizeLiveID)
            let resolvedTranscriptPath = nonEmpty(raw.transcriptPath) ?? live?.transcriptPath

            let diffSummary = AgentSubagentDiffSummaryCache.summary(
                source: record.source,
                id: raw.id,
                transcriptPath: resolvedTranscriptPath
            )

            rawById[raw.id] = AgentSubagentNode(
                id: raw.id,
                parentID: parentID,
                depth: max(1, raw.depth),
                agentType: nonEmpty(raw.agentType) ?? nonEmpty(live?.agentType) ?? "subagent",
                name: nonEmpty(raw.name),
                description: description,
                status: status,
                startedAt: startedAt,
                endedAt: endedAt,
                lastActivity: lastActivity,
                inputTokens: raw.inputTokens,
                outputTokens: raw.outputTokens,
                currentActivity: currentActivity,
                transcriptPath: resolvedTranscriptPath,
                source: record.source,
                diffSummary: diffSummary,
                initialPromptPrefix: nonEmpty(raw.initialPromptPrefix)
            )
        }

        // Merge live-only subagents that have not flushed files to disk yet.
        for (id, live) in liveById where rawById[id] == nil {
            rawById[id] = makeNode(from: live, normalizedId: id, source: record.source)
        }

        return assembleTree(from: Array(rawById.values))
    }

    // MARK: - Tree Assembly & Shared Helpers

    static func assembleTree(from flatNodes: [AgentSubagentNode]) -> [AgentSubagentNode] {
        guard !flatNodes.isEmpty else { return [] }
        let byId = Dictionary(uniqueKeysWithValues: flatNodes.map { ($0.id, $0) })
        var childrenMap: [String: [AgentSubagentNode]] = [:]
        var roots: [AgentSubagentNode] = []

        for node in flatNodes {
            if let parentID = node.parentID,
               parentID != node.id,
               byId[parentID] != nil {
                childrenMap[parentID, default: []].append(node)
            } else {
                roots.append(node)
            }
        }

        func sortKey(_ a: AgentSubagentNode, _ b: AgentSubagentNode) -> Bool {
            let tA = a.startedAt ?? a.lastActivity ?? .distantFuture
            let tB = b.startedAt ?? b.lastActivity ?? .distantFuture
            if tA != tB { return tA < tB }
            return a.id < b.id
        }

        func build(_ node: AgentSubagentNode, depth: Int, visited: inout Set<String>) -> AgentSubagentNode {
            let sortedChildren = (childrenMap[node.id] ?? []).sorted(by: sortKey)
            var builtChildren: [AgentSubagentNode] = []
            for child in sortedChildren where visited.insert(child.id).inserted {
                builtChildren.append(build(child, depth: depth + 1, visited: &visited))
            }
            return AgentSubagentNode(
                id: node.id,
                parentID: node.parentID,
                depth: depth,
                agentType: node.agentType,
                name: node.name,
                description: node.description,
                status: node.status,
                startedAt: node.startedAt,
                endedAt: node.endedAt,
                lastActivity: node.lastActivity,
                inputTokens: node.inputTokens,
                outputTokens: node.outputTokens,
                currentActivity: node.currentActivity,
                transcriptPath: node.transcriptPath,
                source: node.source,
                diffSummary: node.diffSummary,
                initialPromptPrefix: node.initialPromptPrefix,
                children: builtChildren
            )
        }

        var visited = Set<String>()
        var result: [AgentSubagentNode] = []
        for root in roots.sorted(by: sortKey) where visited.insert(root.id).inserted {
            result.append(build(root, depth: 1, visited: &visited))
        }
        return result
    }

    private static func buildNodesFromLiveOnly(
        source: AgentSource,
        liveSubagents: [SubagentState]
    ) -> [AgentSubagentNode] {
        let nodes = liveSubagents.map {
            makeNode(from: $0, normalizedId: stripAgentPrefix($0.agentId), source: source)
        }
        return assembleTree(from: nodes)
    }

    private static func makeNode(
        from live: SubagentState,
        normalizedId: String,
        source: AgentSource
    ) -> AgentSubagentNode {
        let status: AgentSubagentStatus = live.status == .idle ? .completed : .running
        return AgentSubagentNode(
            id: normalizedId,
            parentID: live.parentAgentId.map(stripAgentPrefix),
            depth: 1,
            agentType: live.agentType,
            name: nil,
            description: live.taskDescription ?? "",
            status: status,
            startedAt: live.startTime,
            endedAt: status == .running ? nil : (live.endedAt ?? live.lastActivity),
            lastActivity: live.lastActivity,
            inputTokens: 0,
            outputTokens: 0,
            currentActivity: formatLiveToolActivity(live),
            transcriptPath: live.transcriptPath,
            source: source
        )
    }

    private static func formatLiveToolActivity(_ live: SubagentState?) -> String? {
        guard let live, live.status != .idle else { return nil }
        let desc = nonEmpty(live.toolDescription)
        let tool = nonEmpty(live.currentTool)
        switch (tool, desc) {
        case let (t?, d?) where !d.lowercased().hasPrefix(t.lowercased()):
            return "\(t) \(d)"
        case let (_, d?):
            return d
        case let (t?, nil):
            return t
        default:
            return nil
        }
    }

    private static func summarizeToolCall(name: String, input: [String: Any]?) -> String {
        guard let input else { return name }
        for key in ["description", "file_path", "path", "pattern", "command", "query", "url"] {
            if let value = nonEmpty(input[key] as? String) {
                let compact: String
                if key == "file_path" || key == "path" {
                    compact = (value as NSString).lastPathComponent
                } else {
                    compact = cleanFirstLine(value) ?? value
                }
                let verb: String
                switch name.lowercased() {
                case "read", "read_file": verb = "Reading"
                case "grep", "ripgrep", "search": verb = "Searching"
                case "glob", "find": verb = "Finding"
                case "edit", "strreplace", "write", "apply_patch": verb = "Editing"
                case "bash", "shell", "exec_command": verb = "Running"
                default: verb = name
                }
                let text = "\(verb) \(compact)"
                return text.count > 80 ? String(text.prefix(79)) + "…" : text
            }
        }
        return name
    }

    private static func stripAgentPrefix(_ id: String) -> String {
        id.hasPrefix("agent-") ? String(id.dropFirst("agent-".count)) : id
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func cleanFirstLine(_ text: String) -> String? {
        let line = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
        guard let line else { return nil }
        return line.count > 100 ? String(line.prefix(99)) + "…" : line
    }

    private static func extractFirstLineText(from content: Any?) -> String? {
        guard let full = extractFullText(from: content) else { return nil }
        return cleanFirstLine(full)
    }

    private static func extractFullText(from content: Any?) -> String? {
        if let str = content as? String {
            return str
        }
        if let blocks = content as? [[String: Any]] {
            let texts = blocks.compactMap { block -> String? in
                let type = block["type"] as? String ?? ""
                guard type == "text" || type == "input_text" || type == "output_text" else { return nil }
                return block["text"] as? String
            }
            if !texts.isEmpty {
                return texts.joined(separator: "\n")
            }
        }
        return nil
    }

    private static func readTextBounded(path: String, maxBytes: Int) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let data = handle.readData(ofLength: maxBytes)
        return String(data: data, encoding: .utf8)
    }

    private static func uint64Value(_ value: Any?) -> UInt64 {
        if let num = value as? NSNumber { return num.uint64Value }
        if let val = value as? UInt64 { return val }
        if let val = value as? Int, val > 0 { return UInt64(val) }
        return 0
    }

    private static func maxDate(_ dates: Date?...) -> Date? {
        dates.compactMap { $0 }.max()
    }

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static func parseISODate(_ value: Any?) -> Date? {
        if let str = value as? String {
            return isoFractional.date(from: str) ?? isoPlain.date(from: str)
        }
        if let num = value as? NSNumber {
            let raw = num.doubleValue
            return Date(timeIntervalSince1970: raw > 1e12 ? raw / 1000 : raw)
        }
        return nil
    }
}

// MARK: - Turn-to-Subagent Correlation

struct AgentTurnSubagentRun: Identifiable, Equatable, Sendable {
    let id: String
    let subagentID: String
    let displayName: String
    let description: String
    let status: AgentSubagentStatus
    let durationText: String?
    let diffSummary: AgentSubagentDiffSummary
    let invocationCount: Int
    let transcriptPath: String?
    let isResumed: Bool

    var canOpen: Bool {
        if let transcriptPath, !transcriptPath.isEmpty { return true }
        return false
    }
}

/// Correlates parent conversation turns to the subagents invoked during each turn
/// across Cursor, Claude Code, Codex, TraeCli, and Antigravity (`agy`).
enum AgentTurnSubagentCorrelator {
    private struct ParsedInvocation {
        let toolName: String
        let explicitTargetID: String?
        let outputTargetID: String?
        let subagentType: String?
        let description: String?
        let prompt: String?
        let isResumed: Bool
        let isMessageOnly: Bool
        let timestamp: Date?
    }

    static func correlate(
        turns: [AgentConversationTurn],
        subagentNodes: [AgentSubagentNode],
        now: Date = Date()
    ) -> [String: [AgentTurnSubagentRun]] {
        guard !turns.isEmpty, !subagentNodes.isEmpty else { return [:] }

        let flatNodes = flatten(subagentNodes)
        guard !flatNodes.isEmpty else { return [:] }

        var nodesByID: [String: AgentSubagentNode] = [:]
        nodesByID.reserveCapacity(flatNodes.count)
        for node in flatNodes {
            nodesByID[normalizeID(node.id)] = node
        }

        var claimedNodeIDs = Set<String>()
        var result: [String: [AgentTurnSubagentRun]] = [:]

        for turn in turns {
            var runs: [AgentTurnSubagentRun] = []
            var runIndexBySubagentID: [String: Int] = [:]

            for tool in turn.tools {
                guard let inv = parseInvocation(from: tool, knownNodeIDs: Set(nodesByID.keys)) else {
                    continue
                }
                guard let matched = matchNode(
                    for: inv,
                    nodesByID: nodesByID,
                    allNodes: flatNodes,
                    claimedNodeIDs: claimedNodeIDs
                ) else {
                    continue
                }

                let normID = normalizeID(matched.id)
                if !inv.isResumed {
                    claimedNodeIDs.insert(normID)
                }

                let preferredDescription = nonEmpty(inv.description) ?? matched.displaySummary
                if let existingIdx = runIndexBySubagentID[matched.id] {
                    let prev = runs[existingIdx]
                    runs[existingIdx] = AgentTurnSubagentRun(
                        id: prev.id,
                        subagentID: prev.subagentID,
                        displayName: prev.displayName,
                        description: nonEmpty(inv.description) ?? prev.description,
                        status: prev.status,
                        durationText: prev.durationText,
                        diffSummary: prev.diffSummary,
                        invocationCount: prev.invocationCount + 1,
                        transcriptPath: prev.transcriptPath,
                        isResumed: prev.isResumed && inv.isResumed
                    )
                } else {
                    runIndexBySubagentID[matched.id] = runs.count
                    runs.append(AgentTurnSubagentRun(
                        id: "\(turn.id):sub:\(matched.id)",
                        subagentID: matched.id,
                        displayName: matched.displayName,
                        description: preferredDescription,
                        status: matched.status,
                        durationText: matched.formattedDuration(now: now),
                        diffSummary: matched.diffSummary,
                        invocationCount: 1,
                        transcriptPath: matched.transcriptPath,
                        isResumed: inv.isResumed
                    ))
                }
            }

            if !runs.isEmpty {
                result[turn.id] = runs
            }
        }

        // Attach any currently-running root subagent that hasn't been correlated yet
        // (e.g. live hook state flushed before parent transcript updated) to the latest turn.
        if let lastTurn = turns.last {
            let matchedAnyTurnIDs = Set(result.values.flatMap { $0.map(\.subagentID) })
            let unmatchedRunning = subagentNodes.filter {
                $0.status == .running && !matchedAnyTurnIDs.contains($0.id)
            }
            if !unmatchedRunning.isEmpty {
                var lastRuns = result[lastTurn.id] ?? []
                for node in unmatchedRunning {
                    lastRuns.append(AgentTurnSubagentRun(
                        id: "\(lastTurn.id):sub:\(node.id)",
                        subagentID: node.id,
                        displayName: node.displayName,
                        description: node.displaySummary,
                        status: node.status,
                        durationText: node.formattedDuration(now: now),
                        diffSummary: node.diffSummary,
                        invocationCount: 1,
                        transcriptPath: node.transcriptPath,
                        isResumed: false
                    ))
                }
                result[lastTurn.id] = lastRuns
            }
        }

        return result
    }

    static func isSubagentTool(_ tool: AgentToolUse) -> Bool {
        guard !tool.isThinking else { return false }
        let (unwrappedName, _) = unwrapTool(tool)
        switch unwrappedName.lowercased() {
        case "task", "agent", "invoke_subagent", "spawn_agent":
            return true
        default:
            return false
        }
    }

    static func flatten(_ nodes: [AgentSubagentNode]) -> [AgentSubagentNode] {
        var out: [AgentSubagentNode] = []
        func walk(_ list: [AgentSubagentNode]) {
            for node in list {
                out.append(node)
                if !node.children.isEmpty {
                    walk(node.children)
                }
            }
        }
        walk(nodes)
        return out
    }

    private static func unwrapTool(_ tool: AgentToolUse) -> (name: String, args: [String: Any]?) {
        let rawArgs = parseJSONObject(tool.input)
        if tool.name.lowercased() == "calldynamictool",
           let rawArgs,
           let dynamicName = stringValue(rawArgs, keys: ["toolName", "tool_name", "name"]) {
            let nested = (rawArgs["arguments"] as? [String: Any])
                ?? (rawArgs["input"] as? [String: Any])
                ?? (rawArgs["arguments"] as? String).flatMap(parseJSONObject)
                ?? (rawArgs["input"] as? String).flatMap(parseJSONObject)
            return (dynamicName, nested ?? rawArgs)
        }
        return (tool.name, rawArgs)
    }

    private static func parseInvocation(
        from tool: AgentToolUse,
        knownNodeIDs: Set<String>
    ) -> ParsedInvocation? {
        guard !tool.isThinking else { return nil }
        let (rawName, args) = unwrapTool(tool)
        let lower = rawName.lowercased()

        let isSpawnTool = lower == "task" || lower == "agent" || lower == "invoke_subagent" || lower == "spawn_agent"
        let isMessageTool = lower == "send_input" || lower == "send_message" || lower == "sendmessage"
        guard isSpawnTool || isMessageTool else { return nil }

        let resumeID = stringValue(args, keys: ["resume", "agent_id", "agentId"])
        let messageTargetID = isMessageTool
            ? stringValue(args, keys: ["Recipient", "recipient", "to", "id", "agent_id", "agentId"])
            : nil
        let explicitID = (resumeID ?? messageTargetID).map(normalizeID)

        if isMessageTool {
            guard let explicitID, knownNodeIDs.contains(explicitID) else { return nil }
        }

        let outputID = tool.output.flatMap { extractOutputAgentID(from: $0, knownNodeIDs: knownNodeIDs) }
        let subType = stringValue(args, keys: ["subagent_type", "subagentType", "TypeName", "agent_type", "role", "Role"])
        let desc = stringValue(args, keys: ["description", "Role"])
        let prompt = stringValue(args, keys: ["prompt", "Prompt", "message", "Message"])

        return ParsedInvocation(
            toolName: rawName,
            explicitTargetID: explicitID,
            outputTargetID: outputID,
            subagentType: subType,
            description: desc,
            prompt: prompt,
            isResumed: resumeID != nil || isMessageTool,
            isMessageOnly: isMessageTool,
            timestamp: tool.timestamp
        )
    }

    private static func matchNode(
        for inv: ParsedInvocation,
        nodesByID: [String: AgentSubagentNode],
        allNodes: [AgentSubagentNode],
        claimedNodeIDs: Set<String>
    ) -> AgentSubagentNode? {
        // 1. Exact ID match from input (`resume` / `Recipient` / `id`) or tool output (`conversationId` / `agent_id` / `agentId`).
        if let id = inv.explicitTargetID, let node = nodesByID[id] {
            return node
        }
        if let id = inv.outputTargetID, let node = nodesByID[id] {
            return node
        }
        guard !inv.isMessageOnly else { return nil }

        // Prefer unclaimed nodes first so duplicate prompts/descriptions map 1-to-1 in order.
        let orderedCandidates = allNodes.filter { !claimedNodeIDs.contains(normalizeID($0.id)) }
            + allNodes.filter { claimedNodeIDs.contains(normalizeID($0.id)) }

        // 2. Prompt prefix match (most reliable for Cursor & Claude when tool_result lacks ID).
        if let prompt = inv.prompt {
            let normPrompt = normalizedPrefix(prompt)
            if normPrompt.count >= 16 {
                let probe = String(normPrompt.prefix(80))
                if let hit = orderedCandidates.first(where: { node in
                    guard let nodePrefix = node.initialPromptPrefix.map(normalizedPrefix),
                          nodePrefix.count >= 16 else { return false }
                    let nodeProbe = String(nodePrefix.prefix(80))
                    return nodePrefix.hasPrefix(probe) || normPrompt.hasPrefix(nodeProbe)
                }) {
                    return hit
                }
            }
        }

        // 3. Description + subagentType match.
        if let desc = inv.description {
            let normDesc = desc.trimmingCharacters(in: .whitespacesAndNewlines)
            if !normDesc.isEmpty {
                if let subType = inv.subagentType,
                   let hit = orderedCandidates.first(where: {
                       $0.description.trimmingCharacters(in: .whitespacesAndNewlines) == normDesc
                           && $0.agentType.caseInsensitiveCompare(subType) == .orderedSame
                   }) {
                    return hit
                }
                if let hit = orderedCandidates.first(where: {
                    $0.description.trimmingCharacters(in: .whitespacesAndNewlines) == normDesc
                }) {
                    return hit
                }
            }
        }

        // 4. Timestamp proximity fallback (±15s) for unclaimed nodes of matching type.
        if let ts = inv.timestamp {
            let unclaimed = allNodes.filter { !claimedNodeIDs.contains(normalizeID($0.id)) }
            let near = unclaimed.compactMap { node -> (AgentSubagentNode, TimeInterval)? in
                guard let started = node.startedAt else { return nil }
                let delta = abs(started.timeIntervalSince(ts))
                guard delta <= 15.0 else { return nil }
                return (node, delta)
            }.sorted { $0.1 < $1.1 }

            if let subType = inv.subagentType,
               let typed = near.first(where: { $0.0.agentType.caseInsensitiveCompare(subType) == .orderedSame }) {
                return typed.0
            }
            if let closest = near.first {
                return closest.0
            }
        }

        return nil
    }

    private static func extractOutputAgentID(from output: String, knownNodeIDs: Set<String>) -> String? {
        // Try embedded JSON object first (Agy `conversationId`, Codex `agent_id` / `thread_id`, etc.)
        if let braceStart = output.firstIndex(of: "{"),
           let braceEnd = output.lastIndex(of: "}"),
           braceStart < braceEnd,
           let obj = parseJSONObject(String(output[braceStart...braceEnd])) {
            for key in ["conversationId", "agent_id", "agentId", "thread_id", "id"] {
                if let raw = obj[key] as? String {
                    let norm = normalizeID(raw)
                    if knownNodeIDs.contains(norm) {
                        return norm
                    }
                }
            }
        }

        // Scan `agentId: <id>` / `agent_id: <id>` patterns (Claude Code tool_result text).
        for marker in ["agentId:", "agent_id:", "conversationId:"] {
            if let range = output.range(of: marker) {
                var idx = range.upperBound
                while idx < output.endIndex && (output[idx] == " " || output[idx] == "\"" || output[idx] == "'") {
                    idx = output.index(after: idx)
                }
                var token = ""
                while idx < output.endIndex {
                    let ch = output[idx]
                    if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" {
                        token.append(ch)
                        idx = output.index(after: idx)
                    } else {
                        break
                    }
                }
                let norm = normalizeID(token)
                if !norm.isEmpty && knownNodeIDs.contains(norm) {
                    return norm
                }
            }
        }

        return nil
    }

    private static func normalizeID(_ id: String) -> String {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("agent-") ? String(trimmed.dropFirst("agent-".count)) : trimmed
    }

    private static func normalizedPrefix(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func parseJSONObject(_ raw: String) -> [String: Any]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func stringValue(_ dict: [String: Any]?, keys: [String]) -> String? {
        guard let dict else { return nil }
        for key in keys {
            if let val = dict[key] as? String {
                let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }
}

// MARK: - Subagent Tree Views (Sidebar & Session Detail)

enum AgentSubagentTreeStyle {
    /// Compact two-line-friendly layout for the narrow Agent History sidebar.
    case compact
    /// Wide single-row layout matching the tree panel inside Session Detail.
    case expanded
}

/// Renders a multi-level collapsible subagent tree with crisp branch connector
/// lines (`├─` / `└─`), live status dots, descriptions, duration, and tokens.
struct AgentSubagentTreeView: View {
    let nodes: [AgentSubagentNode]
    var style: AgentSubagentTreeStyle = .compact
    var selectedNodeID: String? = nil
    let onSelect: (AgentSubagentNode) -> Void
    var onViewDiff: ((AgentSubagentNode) -> Void)? = nil

    @State private var collapsedIDs: Set<String> = []

    var body: some View {
        TimelineView(.periodic(from: .now, by: hasRunningNode ? 1.0 : 60.0)) { timeline in
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(nodes.enumerated()), id: \.element.id) { index, node in
                    AgentSubagentBranchView(
                        node: node,
                        ancestorContinuations: [],
                        isLastSibling: index == nodes.count - 1,
                        style: style,
                        now: timeline.date,
                        selectedNodeID: selectedNodeID,
                        collapsedIDs: $collapsedIDs,
                        onSelect: onSelect,
                        onViewDiff: onViewDiff
                    )
                }
            }
        }
    }

    private var hasRunningNode: Bool {
        nodes.contains(where: \.hasRunningDescendant)
    }
}

private struct AgentSubagentBranchView: View {
    let node: AgentSubagentNode
    let ancestorContinuations: [Bool]
    let isLastSibling: Bool
    let style: AgentSubagentTreeStyle
    let now: Date
    let selectedNodeID: String?
    @Binding var collapsedIDs: Set<String>
    let onSelect: (AgentSubagentNode) -> Void
    let onViewDiff: ((AgentSubagentNode) -> Void)?

    @State private var hovering = false

    private var isCollapsed: Bool {
        collapsedIDs.contains(node.id)
    }

    private var isSelected: Bool {
        selectedNodeID == node.id
    }

    private var isClickable: Bool {
        node.transcriptPath != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            rowView
            if !node.children.isEmpty && !isCollapsed {
                ForEach(Array(node.children.enumerated()), id: \.element.id) { index, child in
                    AgentSubagentBranchView(
                        node: child,
                        ancestorContinuations: ancestorContinuations + [!isLastSibling],
                        isLastSibling: index == node.children.count - 1,
                        style: style,
                        now: now,
                        selectedNodeID: selectedNodeID,
                        collapsedIDs: $collapsedIDs,
                        onSelect: onSelect,
                        onViewDiff: onViewDiff
                    )
                }
            }
        }
    }

    private var rowView: some View {
        HStack(spacing: 0) {
            // Tree connector guides (one column per ancestor level).
            if !ancestorContinuations.isEmpty || style == .compact {
                treeGuides
            }

            // Optional collapse chevron when this subagent spawned nested children.
            if !node.children.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        if isCollapsed {
                            collapsedIDs.remove(node.id)
                        } else {
                            collapsedIDs.insert(node.id)
                        }
                    }
                } label: {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Group {
                switch style {
                case .expanded:
                    HStack(spacing: 6) {
                        Button {
                            if isClickable {
                                onSelect(node)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                statusDot

                                Text(node.displayName)
                                    .font(.system(size: 11.5, weight: node.status == .running ? .semibold : .medium, design: .monospaced))
                                    .foregroundStyle(node.status == .running ? Color.primary : Color.primary.opacity(0.78))
                                    .lineLimit(1)
                                    .frame(minWidth: 96, maxWidth: 180, alignment: .leading)

                                if !node.displaySummary.isEmpty {
                                    Text(node.displaySummary)
                                        .font(.system(size: 11.5, weight: node.status == .running ? .medium : .regular))
                                        .foregroundStyle(node.status == .running ? Color.primary : Color.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }

                                Spacer(minLength: 6)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!isClickable)

                        if node.diffSummary.hasChanges {
                            expandedDiffBadge
                        }

                        metricsView
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(rowBackground)
                    )
                    .contentShape(Rectangle())
                case .compact:
                    Button {
                        if isClickable {
                            onSelect(node)
                        }
                    } label: {
                        compactRowContent
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3.5)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(rowBackground)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!isClickable)
                }
            }
            .onHover { hovering = $0 }
            .help(tooltipText)
            .contextMenu {
                if isClickable {
                    Button {
                        onSelect(node)
                    } label: {
                        Label(String(localized: "Open subagent transcript"), systemImage: "arrow.up.right.square")
                    }
                }
                if node.diffSummary.hasChanges, let onViewDiff {
                    Button {
                        onViewDiff(node)
                    } label: {
                        Label(String(localized: "View Diff"), systemImage: "arrow.left.arrow.right")
                    }
                }
                if isClickable || (node.diffSummary.hasChanges && onViewDiff != nil) {
                    Divider()
                }
                Button {
                    AgentSessionActions.copySessionID(node.id)
                } label: {
                    Label(String(localized: "Copy Subagent ID"), systemImage: "doc.on.doc")
                }
                if !node.displaySummary.isEmpty {
                    Button {
                        AgentSessionClipboard.copy(node.displaySummary)
                    } label: {
                        Label(String(localized: "Copy Task Description"), systemImage: "doc.plaintext")
                    }
                }
                if let path = node.transcriptPath,
                   let transcriptURL = AgentHistoryBatchOperations.resolvedFileURL(for: path) {
                    Divider()
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([transcriptURL])
                    } label: {
                        Label(String(localized: "Reveal Transcript in Finder"), systemImage: "folder")
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var rowBackground: Color {
        if isSelected {
            return AdeckHighlight.accent.opacity(0.16)
        }
        if hovering && isClickable {
            return Color.secondary.opacity(0.12)
        }
        return Color.clear
    }

    @ViewBuilder
    private var expandedDiffBadge: some View {
        let badgeLabel = HStack(spacing: 3.5) {
            if node.diffSummary.fileCount > 0 {
                Text(node.diffSummary.fileCount == 1
                    ? String(localized: "1 file")
                    : String(format: String(localized: "%lld files"), Int64(node.diffSummary.fileCount)))
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(.secondary)
            }
            if node.diffSummary.additions > 0 {
                Text("+\(node.diffSummary.additions)")
                    .foregroundStyle(Color.green)
            }
            if node.diffSummary.deletions > 0 {
                Text("−\(node.diffSummary.deletions)")
                    .foregroundStyle(Color.red)
            }
        }
        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
        .monospacedDigit()
        .padding(.horizontal, 5.5)
        .padding(.vertical, 1.5)
        .background(
            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                .fill(Color.secondary.opacity(0.10))
        )

        if let onViewDiff {
            Button {
                onViewDiff(node)
            } label: {
                badgeLabel
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "View diff"))
        } else {
            badgeLabel
        }
    }

    private var compactRowContent: some View {
        VStack(alignment: .leading, spacing: 1.5) {
            HStack(spacing: 5) {
                statusDot

                Text(node.displayName)
                    .font(.system(size: 11, weight: node.status == .running ? .semibold : .medium, design: .monospaced))
                    .foregroundStyle(node.status == .running ? Color.primary : Color.primary.opacity(0.84))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if let duration = node.formattedDuration(now: now) {
                    Text(duration)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            let summary = node.displaySummary
            let tokens = node.formattedTokenMetric
            if !summary.isEmpty || tokens != nil {
                HStack(spacing: 6) {
                    if !summary.isEmpty {
                        Text(summary)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 4)
                    if let tokens {
                        Text(tokens)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                .padding(.leading, 13)
            }
        }
    }

    private var metricsView: some View {
        let parts = [node.formattedDuration(now: now), node.formattedTokenMetric].compactMap { $0 }
        return Group {
            if !parts.isEmpty {
                Text(parts.joined(separator: " · "))
                    .font(.system(size: 11, weight: node.status == .running ? .semibold : .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(node.status == .running ? Color.primary : Color.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var statusDot: some View {
        ZStack {
            switch node.status {
            case .running:
                Circle()
                    .fill(Color.primary)
                    .frame(width: 7, height: 7)
            case .completed:
                Circle()
                    .strokeBorder(Color.secondary.opacity(0.75), lineWidth: 1.25)
                    .frame(width: 7, height: 7)
            case .stopped:
                Circle()
                    .strokeBorder(Color.orange.opacity(0.85), lineWidth: 1.25)
                    .frame(width: 7, height: 7)
            case .failed:
                Circle()
                    .fill(Color.red.opacity(0.9))
                    .frame(width: 7, height: 7)
            }
        }
        .frame(width: 9, height: 9)
    }

    private var treeGuides: some View {
        let indentWidth: CGFloat = style == .expanded ? 16 : 12
        let continuations: [Bool] = style == .expanded
            ? Array(ancestorContinuations.dropFirst())
            : ancestorContinuations
        let depthColumns = continuations.count + 1
        return HStack(spacing: 0) {
            ForEach(0..<depthColumns, id: \.self) { col in
                let isBranchColumn = col == depthColumns - 1
                let drawsVertical = isBranchColumn ? true : continuations[col]
                TreeConnectorSegment(
                    isBranchColumn: isBranchColumn,
                    isLastSibling: isLastSibling,
                    drawsVertical: drawsVertical
                )
                .frame(width: indentWidth)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var tooltipText: String {
        var parts = [node.displayName]
        if !node.displaySummary.isEmpty {
            parts.append(node.displaySummary)
        }
        if let duration = node.formattedDuration(now: now) {
            parts.append(duration)
        }
        if let tokens = node.formattedTokenMetric {
            parts.append(tokens)
        }
        if isClickable {
            parts.append(String(localized: "Open subagent transcript"))
        } else {
            parts.append(String(localized: "No transcript file available yet"))
        }
        return parts.joined(separator: " · ")
    }
}

private struct TreeConnectorSegment: View {
    let isBranchColumn: Bool
    let isLastSibling: Bool
    let drawsVertical: Bool

    var body: some View {
        GeometryReader { geo in
            let midX = geo.size.width * 0.45
            let midY = geo.size.height * 0.5
            Path { path in
                if isBranchColumn {
                    path.move(to: CGPoint(x: midX, y: 0))
                    path.addLine(to: CGPoint(x: midX, y: isLastSibling ? midY : geo.size.height))
                    path.move(to: CGPoint(x: midX, y: midY))
                    path.addLine(to: CGPoint(x: geo.size.width - 1, y: midY))
                } else if drawsVertical {
                    path.move(to: CGPoint(x: midX, y: 0))
                    path.addLine(to: CGPoint(x: midX, y: geo.size.height))
                }
            }
            .stroke(Color.secondary.opacity(0.32), lineWidth: 1)
        }
    }
}
