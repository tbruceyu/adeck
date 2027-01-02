#if os(macOS)
import AdeckCore
import AdeckHUD
import AppKit
import Foundation
import SwiftUI

// MARK: - Unified Session Search Domain Models

enum UnifiedSessionSearchScope: String, CaseIterable, Identifiable, Sendable {
    case all
    case running
    case bot
    case history

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .all: return String(localized: "All")
        case .running: return String(localized: "Running")
        case .bot: return String(localized: "Bots")
        case .history: return String(localized: "History")
        }
    }

    func next(reverse: Bool = false) -> UnifiedSessionSearchScope {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .all }
        let step = reverse ? all.count - 1 : 1
        return all[(idx + step) % all.count]
    }
}

enum UnifiedSessionBucket: String, Equatable, Hashable, Sendable {
    case running
    case bot
    case history

    var sectionTitle: String {
        switch self {
        case .running: return String(localized: "Running Agents")
        case .bot: return String(localized: "Bots")
        case .history: return String(localized: "History")
        }
    }
}

enum UnifiedSessionMatchRole: String, Equatable, Hashable, Sendable {
    case user
    case assistant
    case tool
    case diff
    case bot
    case title

    var badgeTitle: String {
        switch self {
        case .user: return String(localized: "Prompt")
        case .assistant: return String(localized: "Reply")
        case .tool: return String(localized: "Tool")
        case .diff: return String(localized: "Diff")
        case .bot: return String(localized: "Bot")
        case .title: return String(localized: "Title")
        }
    }

    var isMonospacedCode: Bool {
        self == .tool || self == .diff
    }

    var badgeForeground: Color {
        switch self {
        case .user, .bot: return AdeckHighlight.foreground
        case .assistant, .title: return .secondary
        case .tool: return .orange
        case .diff: return TabRailAdaptiveColor.runningGreenColor
        }
    }

    var badgeBackground: Color {
        switch self {
        case .user, .bot: return AdeckHighlight.accent.opacity(0.14)
        case .assistant, .title: return Color.primary.opacity(0.07)
        case .tool: return Color.orange.opacity(0.14)
        case .diff: return TabRailAdaptiveColor.runningGreenColor.opacity(0.14)
        }
    }
}

struct UnifiedSessionMatchSnippet: Identifiable, Equatable, Sendable {
    let id: String
    let turnID: String?
    let turnIndex: Int
    let role: UnifiedSessionMatchRole
    let excerpt: String
    let fullText: String
    let matchCount: Int
    let timestamp: Date?
}

struct UnifiedSessionSearchItem: Identifiable, Equatable, Sendable {
    enum Payload: Equatable, Sendable {
        case agent(
            record: AgentSessionRecord,
            directoryExists: Bool,
            surfaceID: String?,
            isVisualAgent: Bool,
            liveStatus: TabRailVisualStatus
        )
        case bot(
            summary: AdeckDaemonConversationSummary,
            botName: String,
            botAccentColorHex: String?
        )
    }

    let id: String
    let bucket: UnifiedSessionBucket
    let title: String
    let directoryPath: String
    let shortDirectory: String
    let sourceID: String
    let sourceDisplayName: String
    let lastModified: Date
    let totalHits: Int
    let titleMatched: Bool
    let snippets: [UnifiedSessionMatchSnippet]
    let relevanceScore: Int
    let payload: Payload

    var agentRecord: AgentSessionRecord? {
        if case .agent(let record, _, _, _, _) = payload { return record }
        return nil
    }

    var botSummary: AdeckDaemonConversationSummary? {
        if case .bot(let summary, _, _) = payload { return summary }
        return nil
    }

    var isRunningAgent: Bool {
        bucket == .running
    }

    var isVisualAgent: Bool {
        if case .agent(_, _, _, let isVisual, _) = payload { return isVisual }
        return false
    }

    var liveSurfaceID: String? {
        if case .agent(_, _, let sid, _, _) = payload { return sid }
        return nil
    }

    var liveStatus: TabRailVisualStatus {
        switch payload {
        case .agent(_, _, _, _, let status):
            return status
        case .bot(let summary, _, _):
            if summary.isLiveRunning { return .working }
            if summary.activeRunState == .awaitingConfiguration { return .attention }
            return .idle
        }
    }

    var workingDirectoryIfExisting: String? {
        switch payload {
        case .agent(_, let exists, _, _, _):
            return exists && !directoryPath.isEmpty ? directoryPath : nil
        case .bot:
            return directoryPath.isEmpty ? nil : directoryPath
        }
    }

    static func shortDirectoryLabel(for path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let stripped = trimmed.hasSuffix("/") && trimmed.count > 1
            ? String(trimmed.dropLast())
            : trimmed
        return (stripped as NSString).lastPathComponent
    }
}

// MARK: - Highlighting & Snippet Extraction (Pure & Unit-Testable)

enum UnifiedSearchHighlighter {
    static let maxSnippetsPerSession = 5

    /// Renders `text` with all matches of `pattern` highlighted using `AdeckHighlight`.
    static func highlightedAttributedString(
        _ text: String,
        pattern: AgentSessionSearchPattern?,
        baseColor: Color? = nil
    ) -> AttributedString {
        var result = AttributedString(text)
        if let baseColor {
            result.foregroundColor = baseColor
        }
        guard let pattern, !text.isEmpty else { return result }

        let matches = pattern.ranges(in: text)
        for range in matches.prefix(40) {
            if let attrRange = Range(range, in: result) {
                result[attrRange].backgroundColor = AdeckHighlight.accent.opacity(0.24)
                result[attrRange].foregroundColor = AdeckHighlight.foreground
                result[attrRange].inlinePresentationIntent = .stronglyEmphasized
            }
        }
        return result
    }

    /// Extracts a bounded single-line keyword-in-context excerpt around the first match
    /// plus total match count within `text`.
    static func extractTextSnippet(
        from text: String,
        pattern: AgentSessionSearchPattern,
        radius: Int = 44
    ) -> (excerpt: String, count: Int)? {
        let matches = pattern.ranges(in: text)
        guard let first = matches.first else { return nil }

        let start = text.index(
            first.lowerBound,
            offsetBy: -radius,
            limitedBy: text.startIndex
        ) ?? text.startIndex
        let end = text.index(
            first.upperBound,
            offsetBy: radius + 28,
            limitedBy: text.endIndex
        ) ?? text.endIndex

        let rawSlice = String(text[start..<end])
        let cleaned = collapseWhitespace(rawSlice)
        let prefix = start > text.startIndex ? "…" : ""
        let suffix = end < text.endIndex ? "…" : ""
        return ("\(prefix)\(cleaned)\(suffix)", matches.count)
    }

    /// Extracts structured per-turn matched snippets from a conversation message array,
    /// preserving `turn.id` so clicking a snippet scrolls directly to that exact turn.
    static func extractSnippets(
        from messages: [ConversationMessage],
        pattern: AgentSessionSearchPattern,
        maxSnippets: Int = maxSnippetsPerSession
    ) -> (totalHits: Int, snippets: [UnifiedSessionMatchSnippet]) {
        guard !messages.isEmpty, maxSnippets > 0 else { return (0, []) }
        let turns = AgentConversationTurnBuilder.build(detail: AgentSessionDetail(
            messages: messages,
            tools: [],
            diffs: []
        ))

        var totalHits = 0
        var snippets: [UnifiedSessionMatchSnippet] = []

        for (idx, turn) in turns.enumerated() {
            let ordinal = idx + 1
            if let prompt = turn.prompt,
               let (excerpt, count) = extractTextSnippet(from: prompt.text, pattern: pattern) {
                totalHits += count
                if snippets.count < maxSnippets {
                    snippets.append(UnifiedSessionMatchSnippet(
                        id: "\(turn.id):u:\(ordinal)",
                        turnID: turn.id,
                        turnIndex: ordinal,
                        role: .user,
                        excerpt: excerpt,
                        fullText: trimmedBlock(prompt.text),
                        matchCount: count,
                        timestamp: prompt.timestamp
                    ))
                }
            }
            for (rIdx, reply) in turn.responses.enumerated() {
                if let (excerpt, count) = extractTextSnippet(from: reply.text, pattern: pattern) {
                    totalHits += count
                    if snippets.count < maxSnippets {
                        let role: UnifiedSessionMatchRole = (reply.text.contains("\n@@ ") || reply.text.hasPrefix("diff --git"))
                            ? .diff
                            : .assistant
                        snippets.append(UnifiedSessionMatchSnippet(
                            id: "\(turn.id):a:\(rIdx)",
                            turnID: turn.id,
                            turnIndex: ordinal,
                            role: role,
                            excerpt: excerpt,
                            fullText: trimmedBlock(reply.text),
                            matchCount: count,
                            timestamp: reply.timestamp
                        ))
                    }
                }
            }
        }

        return (totalHits, snippets)
    }

    /// Extracts structured snippets from a plain concatenated searchable document body
    /// (used as a zero-disk fast fallback when only the FTS index body is loaded).
    static func extractSnippets(
        fromBodyText bodyText: String,
        pattern: AgentSessionSearchPattern,
        maxSnippets: Int = maxSnippetsPerSession
    ) -> (totalHits: Int, snippets: [UnifiedSessionMatchSnippet]) {
        guard !bodyText.isEmpty, maxSnippets > 0 else { return (0, []) }
        let paragraphs = bodyText.components(separatedBy: "\n")
        var totalHits = 0
        var snippets: [UnifiedSessionMatchSnippet] = []

        for (idx, para) in paragraphs.enumerated() where !para.isEmpty {
            if let (excerpt, count) = extractTextSnippet(from: para, pattern: pattern) {
                totalHits += count
                if snippets.count < maxSnippets {
                    let role: UnifiedSessionMatchRole
                    if para.hasPrefix("diff --git") || para.contains("@@ ") {
                        role = .diff
                    } else if para.hasPrefix("$ ") || para.hasPrefix("cargo ") || para.hasPrefix("git ") {
                        role = .tool
                    } else {
                        role = .assistant
                    }
                    snippets.append(UnifiedSessionMatchSnippet(
                        id: "body:\(idx)",
                        turnID: nil,
                        turnIndex: idx + 1,
                        role: role,
                        excerpt: excerpt,
                        fullText: trimmedBlock(para),
                        matchCount: count,
                        timestamp: nil
                    ))
                }
            }
        }
        return (totalHits, snippets)
    }

    /// Computes monotonic relevance score: Running > Active Bot > Bot > Title > Body hits > Recency.
    static func relevanceScore(
        bucket: UnifiedSessionBucket,
        isActiveLive: Bool,
        titleMatched: Bool,
        bodyHits: Int,
        lastModified: Date
    ) -> Int {
        let bucketBoost: Int
        switch bucket {
        case .running: bucketBoost = 100_000
        case .bot: bucketBoost = isActiveLive ? 60_000 : 30_000
        case .history: bucketBoost = 0
        }
        let titleBoost = titleMatched ? 10_000 : 0
        let bodyBoost = min(bodyHits, 12) * 600
        let recencyTie = max(0, min(5_000, Int(lastModified.timeIntervalSince1970 / 60.0) % 5_000))
        return bucketBoost + titleBoost + bodyBoost + recencyTie
    }

    static func collapseWhitespace(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private static func trimmedBlock(_ text: String, maxLength: Int = 520) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength else { return trimmed }
        return String(trimmed.prefix(maxLength)) + "…"
    }
}

// MARK: - Live Running Agent & Bot Snapshot Collectors

@MainActor
enum UnifiedSessionCollector {
    /// Collects all currently live/running CLI Agent instances across every open
    /// Adeck terminal & visual Agent tab so they are always searchable.
    static func liveRunningAgentItems() -> (items: [UnifiedSessionSearchItem], activeSessionIDs: Set<String>) {
        var items: [UnifiedSessionSearchItem] = []
        var activeIDs = Set<String>()
        var seenSurfaceIDs = Set<String>()

        let controllers = BaseTerminalController.allLive.filter { !($0 is ALController) }
        for controller in controllers {
            let visualPresentation = controller.visualAgentPresentation
            let isFullTabVisual = visualPresentation != nil

            // Handle headless streaming visual session that has no live surface tree.
            if case .streamingSession(let binding) = visualPresentation {
                let source = AgentSessionRecord.source(forSessionSource: binding.sourceID)
                let sessionID = binding.cliSessionID ?? binding.sessionID
                activeIDs.insert(sessionID)
                let cwd = binding.workingDirectory
                let title = (binding.title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                    ?? binding.displayName
                let record = AgentSessionRecord(
                    id: sessionID,
                    source: source,
                    title: title,
                    transcriptPath: "",
                    lastModified: Date(),
                    isRunning: binding.isRunning,
                    titleIsSummary: true
                )
                let status: TabRailVisualStatus = binding.isRunning ? .working : .idle
                items.append(UnifiedSessionSearchItem(
                    id: "running:\(sessionID)",
                    bucket: .running,
                    title: title,
                    directoryPath: cwd,
                    shortDirectory: UnifiedSessionSearchItem.shortDirectoryLabel(for: cwd),
                    sourceID: source.id,
                    sourceDisplayName: source.displayName,
                    lastModified: Date(),
                    totalHits: 0,
                    titleMatched: false,
                    snippets: [],
                    relevanceScore: UnifiedSearchHighlighter.relevanceScore(
                        bucket: .running,
                        isActiveLive: binding.isRunning,
                        titleMatched: false,
                        bodyHits: 0,
                        lastModified: Date()
                    ),
                    payload: .agent(
                        record: record,
                        directoryExists: !cwd.isEmpty && FileManager.default.fileExists(atPath: cwd),
                        surfaceID: nil,
                        isVisualAgent: true,
                        liveStatus: status
                    )
                ))
                continue
            }

            let paneVisuals = controller.paneVisualAgentSessions
            for surface in controller.allManagedSurfaces where !surface.processExited {
                let sid = surface.id.uuidString
                guard seenSurfaceIDs.insert(sid).inserted else { continue }

                let hudMatch = AdeckHUDManager.shared.session(forSurfaceId: sid)
                let paneVisualBinding = paneVisuals[surface.id]
                let visualSource = TabRailAgentResolver.visualAgentSource(for: visualPresentation)
                    ?? paneVisualBinding.flatMap { TabRailAgentResolver.normalizedCanonicalSource($0.record.source.id) }
                let resolvedSourceID = visualSource
                    ?? TabRailAgentResolver.resolveAgentSource(for: surface, hookSource: hudMatch?.session.source)
                guard let sourceID = resolvedSourceID, !sourceID.isEmpty else { continue }

                let source = AgentSessionRecord.source(forSessionSource: sourceID)
                let isVisual = isFullTabVisual || paneVisualBinding != nil
                let cwd = hudMatch?.session.cwd
                    ?? surface.effectivePwd
                    ?? paneVisualBinding?.workingDirectory
                    ?? ""

                let sessionID: String
                let transcriptPath: String
                let lastModified: Date
                let isRunning: Bool
                let liveStatus: TabRailVisualStatus

                if let hudMatch {
                    let s = hudMatch.session
                    sessionID = s.displaySessionId(sessionId: hudMatch.sessionId)
                    transcriptPath = s.transcriptPath ?? ""
                    lastModified = s.lastActivity
                    isRunning = (s.status == .running || s.status == .processing)
                    let execStatus: AgentTabExecutionStatus? = switch s.status {
                    case .running, .processing: .working
                    case .waitingApproval, .waitingQuestion: .waiting
                    case .idle, .errored: nil
                    }
                    liveStatus = TabRailVisualStatus.resolve(
                        hasAgentAttention: controller.hasAgentAttention || s.status == .waitingApproval || s.status == .waitingQuestion,
                        hasBell: controller.bell,
                        hasUnseenAgentCompletion: surface.unseenAgentCompletion
                            || AdeckHUDManager.shared.hasUnseenCompletion(forSurfaceId: sid),
                        executionStatus: execStatus,
                        residencyState: .live,
                        tabColor: .none
                    )
                } else if let binding = paneVisualBinding ?? visualPresentation?.sessionBinding {
                    sessionID = binding.record.id
                    transcriptPath = binding.record.transcriptPath
                    lastModified = binding.record.lastModified
                    isRunning = binding.record.isRunning
                    liveStatus = binding.record.isRunning ? .working : .idle
                } else {
                    sessionID = "surface:\(sid)"
                    transcriptPath = ""
                    lastModified = Date()
                    let oscStatus = TabRailAgentResolver.inferredNativeExecutionStatus(from: surface.title)
                    isRunning = oscStatus == .working
                    liveStatus = TabRailVisualStatus.resolve(
                        hasAgentAttention: controller.hasAgentAttention || oscStatus == .waiting,
                        hasBell: controller.bell,
                        hasUnseenAgentCompletion: surface.unseenAgentCompletion,
                        executionStatus: oscStatus,
                        residencyState: .live,
                        tabColor: .none
                    )
                }

                activeIDs.insert(sessionID)
                if let hudRawID = hudMatch?.sessionId {
                    activeIDs.insert(hudRawID)
                }

                let rawTitle: String = {
                    if let hudMatch,
                       let resolved = AgentTargetLabelFormatter.resolvedSessionTitle(
                           sourceID: source.id,
                           sessionID: sessionID,
                           session: hudMatch.session,
                           controllerTitleOverride: controller.titleOverride,
                           surfaceTitle: surface.title
                       ), !resolved.isEmpty {
                        return resolved
                    }
                    if let binding = paneVisualBinding ?? visualPresentation?.sessionBinding,
                       !binding.record.title.isEmpty {
                        return binding.record.title
                    }
                    let clean = TabRailAgentResolver.railRowDisplayTitle(surface.title)
                    return clean.isEmpty ? source.displayName : clean
                }()

                let record = AgentSessionCustomTitleStore.shared.applyingCustomTitle(
                    to: AgentSessionRecord(
                        id: sessionID,
                        source: source,
                        title: rawTitle,
                        transcriptPath: transcriptPath,
                        lastModified: lastModified,
                        isRunning: isRunning,
                        titleIsSummary: true,
                        liveSurfaceID: sid
                    )
                )

                var defaultSnippets: [UnifiedSessionMatchSnippet] = []
                if let preview = hudMatch?.session.lastAssistantMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !preview.isEmpty {
                    defaultSnippets.append(UnifiedSessionMatchSnippet(
                        id: "live-preview:\(sid)",
                        turnID: nil,
                        turnIndex: 1,
                        role: .assistant,
                        excerpt: UnifiedSearchHighlighter.collapseWhitespace(String(preview.prefix(120))),
                        fullText: preview,
                        matchCount: 0,
                        timestamp: lastModified
                    ))
                } else if let prompt = hudMatch?.session.lastUserPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !prompt.isEmpty {
                    defaultSnippets.append(UnifiedSessionMatchSnippet(
                        id: "live-prompt:\(sid)",
                        turnID: nil,
                        turnIndex: 1,
                        role: .user,
                        excerpt: UnifiedSearchHighlighter.collapseWhitespace(String(prompt.prefix(120))),
                        fullText: prompt,
                        matchCount: 0,
                        timestamp: lastModified
                    ))
                }

                items.append(UnifiedSessionSearchItem(
                    id: "running:\(sid)",
                    bucket: .running,
                    title: record.title,
                    directoryPath: cwd,
                    shortDirectory: UnifiedSessionSearchItem.shortDirectoryLabel(for: cwd),
                    sourceID: source.id,
                    sourceDisplayName: source.displayName,
                    lastModified: lastModified,
                    totalHits: 0,
                    titleMatched: false,
                    snippets: defaultSnippets,
                    relevanceScore: UnifiedSearchHighlighter.relevanceScore(
                        bucket: .running,
                        isActiveLive: liveStatus == .working || liveStatus == .attention,
                        titleMatched: false,
                        bodyHits: 0,
                        lastModified: lastModified
                    ),
                    payload: .agent(
                        record: record,
                        directoryExists: !cwd.isEmpty && FileManager.default.fileExists(atPath: cwd),
                        surfaceID: sid,
                        isVisualAgent: isVisual,
                        liveStatus: liveStatus
                    )
                ))
            }
        }

        return (items, activeIDs)
    }

    /// Collects current Bot sessions from `AdeckDaemonStore.shared`.
    static func botSessionItems() -> [UnifiedSessionSearchItem] {
        let store = AdeckDaemonStore.shared
        let botByID = Dictionary(uniqueKeysWithValues: store.bots.map { ($0.id, $0) })
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoFallback = ISO8601DateFormatter()

        return store.sessions.compactMap { summary in
            let hasContent = summary.messageCount > 0
                || summary.hasActiveRun
                || summary.hasExplicitTitle
            guard hasContent else { return nil }
            let bot = botByID[summary.effectiveBotID]
            let botName = bot?.name ?? summary.effectiveBotID.capitalized
            let title = summary.hasExplicitTitle
                ? summary.resolvedTitle
                : (summary.preview.map { UnifiedSearchHighlighter.collapseWhitespace(String($0.prefix(80))) } ?? botName)
            let rawDate = summary.updatedAt ?? summary.createdAt ?? ""
            let date = isoFormatter.date(from: rawDate) ?? isoFallback.date(from: rawDate) ?? Date()
            let workspace = summary.workspacePath ?? ""

            var defaultSnippets: [UnifiedSessionMatchSnippet] = []
            if let preview = summary.preview?.trimmingCharacters(in: .whitespacesAndNewlines),
               !preview.isEmpty {
                defaultSnippets.append(UnifiedSessionMatchSnippet(
                    id: "bot-preview:\(summary.id)",
                    turnID: nil,
                    turnIndex: 1,
                    role: .bot,
                    excerpt: UnifiedSearchHighlighter.collapseWhitespace(String(preview.prefix(120))),
                    fullText: preview,
                    matchCount: 0,
                    timestamp: date
                ))
            }

            return UnifiedSessionSearchItem(
                id: "bot:\(summary.id)",
                bucket: .bot,
                title: title,
                directoryPath: workspace,
                shortDirectory: botName,
                sourceID: "bot",
                sourceDisplayName: botName,
                lastModified: date,
                totalHits: 0,
                titleMatched: false,
                snippets: defaultSnippets,
                relevanceScore: UnifiedSearchHighlighter.relevanceScore(
                    bucket: .bot,
                    isActiveLive: summary.isLiveRunning,
                    titleMatched: false,
                    bodyHits: 0,
                    lastModified: date
                ),
                payload: .bot(
                    summary: summary,
                    botName: botName,
                    botAccentColorHex: nil
                )
            )
        }
    }
}

// MARK: - Unified Search Execution Engine

enum UnifiedSessionSearchEngine {
    /// Strict cap for AgenticLauncher root page so session matches never drown out
    /// Applications, Commands, Skills, or Calculator rows.
    static let alRootMaxLiveItems = 3

    /// Runs a full-text search across Running Agents, Bots, and Historical Agent sessions.
    static func search(
        query rawQuery: String,
        options: AgentSessionSearchOptions,
        scope: UnifiedSessionSearchScope,
        agentFilterID: String?,
        directoryFilterPath: String?,
        runningItems: [UnifiedSessionSearchItem],
        botItems: [UnifiedSessionSearchItem],
        historyRecords: [AgentSessionHistoryRecord],
        excludingLiveSessionIDs: Set<String>
    ) async -> [UnifiedSessionSearchItem] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        // Fetch daemon-side Bot FTS hits asynchronously when a query is active.
        let daemonBotHitsBySession: [String: [AdeckDaemonClient.DaemonSessionSearchHit]]
        if !query.isEmpty && (scope == .all || scope == .bot) && (agentFilterID == nil || agentFilterID == "bot") {
            let hits = (try? await AdeckDaemonClient.shared.searchSessions(query: query, limit: 50)) ?? []
            daemonBotHitsBySession = Dictionary(grouping: hits, by: \.sessionID)
        } else {
            daemonBotHitsBySession = [:]
        }

        // Capture cached Bot snapshots on MainActor before hopping to worker thread.
        let cachedBotMessagesByID: [String: [(role: String, text: String, date: Date?)]] = await MainActor.run {
            var map: [String: [(role: String, text: String, date: Date?)]] = [:]
            guard !query.isEmpty else { return map }
            let store = AdeckDaemonStore.shared
            for item in botItems {
                if case .bot(let summary, _, _) = item.payload,
                   let snap = store.cachedSnapshot(for: summary.id) {
                    map[summary.id] = snap.messages.map { ($0.role.rawValue, $0.content, nil) }
                }
            }
            return map
        }

        let worker = Task.detached(priority: .userInitiated) { () -> [UnifiedSessionSearchItem] in
            let pattern: AgentSessionSearchPattern? = query.isEmpty
                ? nil
                : (try? AgentSessionSearchPattern(query: query, options: options))
            if !query.isEmpty && pattern == nil {
                return []
            }

            var output: [UnifiedSessionSearchItem] = []

            // 1. Running Agents
            if scope == .all || scope == .running {
                for item in runningItems {
                    guard !Task.isCancelled else { return [] }
                    guard matchesFilters(item: item, agentFilterID: agentFilterID, directoryFilterPath: directoryFilterPath) else {
                        continue
                    }
                    if let pattern {
                        if let matched = matchAgentItem(item, pattern: pattern) {
                            output.append(matched)
                        }
                    } else {
                        output.append(item)
                    }
                }
            }

            // 2. Bots
            if scope == .all || scope == .bot {
                for item in botItems {
                    guard !Task.isCancelled else { return [] }
                    guard matchesFilters(item: item, agentFilterID: agentFilterID, directoryFilterPath: directoryFilterPath) else {
                        continue
                    }
                    if let pattern {
                        if let matched = matchBotItem(
                            item,
                            pattern: pattern,
                            daemonHits: item.botSummary.flatMap { daemonBotHitsBySession[$0.id] } ?? [],
                            cachedMessages: item.botSummary.flatMap { cachedBotMessagesByID[$0.id] } ?? []
                        ) {
                            output.append(matched)
                        }
                    } else {
                        output.append(item)
                    }
                }
            }

            // 3. Historical Agent Sessions (FTS5 accelerated + structured snippet extraction)
            if scope == .all || scope == .history {
                let candidates = historyRecords.filter { hist in
                    !hist.record.isRunning
                        && !hist.isBotExecutionRecord
                        && !excludingLiveSessionIDs.contains(hist.record.id)
                        && (agentFilterID == nil || hist.record.source.id == agentFilterID)
                        && (directoryFilterPath == nil || CwdMatch.matches(recorded: hist.directoryPath, target: directoryFilterPath!))
                }

                if let pattern {
                    let matchedHistory = searchHistoryCandidates(
                        candidates,
                        query: query,
                        options: options,
                        pattern: pattern
                    )
                    output.append(contentsOf: matchedHistory)
                } else {
                    for hist in candidates.prefix(80) {
                        output.append(makeHistoryItem(hist, totalHits: 0, titleMatched: false, snippets: []))
                    }
                }
            }

            output.sort { lhs, rhs in
                if lhs.relevanceScore != rhs.relevanceScore {
                    return lhs.relevanceScore > rhs.relevanceScore
                }
                return lhs.lastModified > rhs.lastModified
            }
            return output
        }

        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func matchesFilters(
        item: UnifiedSessionSearchItem,
        agentFilterID: String?,
        directoryFilterPath: String?
    ) -> Bool {
        if let agentFilterID, item.sourceID != agentFilterID {
            return false
        }
        if let directoryFilterPath,
           !CwdMatch.matches(recorded: item.directoryPath, target: directoryFilterPath) {
            return false
        }
        return true
    }

    private static func matchAgentItem(
        _ item: UnifiedSessionSearchItem,
        pattern: AgentSessionSearchPattern
    ) -> UnifiedSessionSearchItem? {
        let titleHits = pattern.ranges(in: item.title).count
            + pattern.ranges(in: item.directoryPath).count
            + pattern.ranges(in: item.sourceDisplayName).count

        var bodyHits = 0
        var snippets: [UnifiedSessionMatchSnippet] = []

        if let record = item.agentRecord, !record.isRemote, !record.transcriptPath.isEmpty {
            let messages = AgentSessionScanner.conversation(for: record)
            let extracted = UnifiedSearchHighlighter.extractSnippets(from: messages, pattern: pattern)
            bodyHits = extracted.totalHits
            snippets = extracted.snippets
        } else if let preview = item.snippets.first?.fullText,
                  let (excerpt, count) = UnifiedSearchHighlighter.extractTextSnippet(from: preview, pattern: pattern) {
            bodyHits = count
            snippets = [UnifiedSessionMatchSnippet(
                id: "live:\(item.id)",
                turnID: nil,
                turnIndex: 1,
                role: .assistant,
                excerpt: excerpt,
                fullText: preview,
                matchCount: count,
                timestamp: item.lastModified
            )]
        }

        let totalHits = titleHits + bodyHits
        guard totalHits > 0 else { return nil }

        let score = UnifiedSearchHighlighter.relevanceScore(
            bucket: item.bucket,
            isActiveLive: item.liveStatus == .working || item.liveStatus == .attention,
            titleMatched: titleHits > 0,
            bodyHits: bodyHits,
            lastModified: item.lastModified
        )

        return UnifiedSessionSearchItem(
            id: item.id,
            bucket: item.bucket,
            title: item.title,
            directoryPath: item.directoryPath,
            shortDirectory: item.shortDirectory,
            sourceID: item.sourceID,
            sourceDisplayName: item.sourceDisplayName,
            lastModified: item.lastModified,
            totalHits: totalHits,
            titleMatched: titleHits > 0,
            snippets: snippets,
            relevanceScore: score,
            payload: item.payload
        )
    }

    private static func matchBotItem(
        _ item: UnifiedSessionSearchItem,
        pattern: AgentSessionSearchPattern,
        daemonHits: [AdeckDaemonClient.DaemonSessionSearchHit],
        cachedMessages: [(role: String, text: String, date: Date?)]
    ) -> UnifiedSessionSearchItem? {
        let titleHits = pattern.ranges(in: item.title).count
            + pattern.ranges(in: item.shortDirectory).count
            + pattern.ranges(in: item.directoryPath).count

        var bodyHits = 0
        var snippets: [UnifiedSessionMatchSnippet] = []

        if !daemonHits.isEmpty {
            for (idx, hit) in daemonHits.enumerated() {
                if let (excerpt, count) = UnifiedSearchHighlighter.extractTextSnippet(from: hit.snippet, pattern: pattern) {
                    bodyHits += count
                    if snippets.count < UnifiedSearchHighlighter.maxSnippetsPerSession {
                        let role: UnifiedSessionMatchRole = hit.role.lowercased() == "user" ? .user : .bot
                        snippets.append(UnifiedSessionMatchSnippet(
                            id: "bot-hit:\(hit.id)",
                            turnID: nil,
                            turnIndex: idx + 1,
                            role: role,
                            excerpt: excerpt,
                            fullText: hit.snippet,
                            matchCount: count,
                            timestamp: nil
                        ))
                    }
                }
            }
        } else if !cachedMessages.isEmpty {
            for (idx, msg) in cachedMessages.enumerated() {
                if let (excerpt, count) = UnifiedSearchHighlighter.extractTextSnippet(from: msg.text, pattern: pattern) {
                    bodyHits += count
                    if snippets.count < UnifiedSearchHighlighter.maxSnippetsPerSession {
                        let role: UnifiedSessionMatchRole = msg.role.lowercased() == "user" ? .user : .bot
                        snippets.append(UnifiedSessionMatchSnippet(
                            id: "bot-cache:\(item.id):\(idx)",
                            turnID: nil,
                            turnIndex: idx + 1,
                            role: role,
                            excerpt: excerpt,
                            fullText: msg.text,
                            matchCount: count,
                            timestamp: msg.date
                        ))
                    }
                }
            }
        } else if let preview = item.botSummary?.preview,
                  let (excerpt, count) = UnifiedSearchHighlighter.extractTextSnippet(from: preview, pattern: pattern) {
            bodyHits += count
            snippets.append(UnifiedSessionMatchSnippet(
                id: "bot-prev:\(item.id)",
                turnID: nil,
                turnIndex: 1,
                role: .bot,
                excerpt: excerpt,
                fullText: preview,
                matchCount: count,
                timestamp: item.lastModified
            ))
        }

        let totalHits = titleHits + bodyHits
        guard totalHits > 0 else { return nil }

        let score = UnifiedSearchHighlighter.relevanceScore(
            bucket: .bot,
            isActiveLive: item.botSummary?.isLiveRunning == true,
            titleMatched: titleHits > 0,
            bodyHits: bodyHits,
            lastModified: item.lastModified
        )

        return UnifiedSessionSearchItem(
            id: item.id,
            bucket: .bot,
            title: item.title,
            directoryPath: item.directoryPath,
            shortDirectory: item.shortDirectory,
            sourceID: item.sourceID,
            sourceDisplayName: item.sourceDisplayName,
            lastModified: item.lastModified,
            totalHits: totalHits,
            titleMatched: titleHits > 0,
            snippets: snippets,
            relevanceScore: score,
            payload: item.payload
        )
    }

    private static func searchHistoryCandidates(
        _ candidates: [AgentSessionHistoryRecord],
        query: String,
        options: AgentSessionSearchOptions,
        pattern: AgentSessionSearchPattern
    ) -> [UnifiedSessionSearchItem] {
        let indexDB = AdeckIndexDatabase.shared
        let storedMtimes = indexDB.loadSearchDocMtimes()
        var freshKeys = Set<String>()
        for hist in candidates where !hist.record.isRemote {
            let key = AgentHistorySearch.docKey(for: hist.record)
            if let stored = storedMtimes[key],
               abs(stored - hist.record.lastModified.timeIntervalSince1970) < 0.001 {
                freshKeys.insert(key)
            }
        }

        let ftsMatches: Set<String>? = if AgentHistorySearch.supportsTrigramFTS(query: query, options: options) {
            indexDB.ftsMatchDocKeys(query: query, among: freshKeys)
        } else {
            nil
        }

        var matched: [UnifiedSessionSearchItem] = []
        var pendingWrites: [AdeckIndexDatabase.SearchDocRow] = []
        var structuredParseBudget = 40

        for hist in candidates {
            guard !Task.isCancelled else { return [] }
            let titleHits = pattern.ranges(in: hist.record.title).count
                + pattern.ranges(in: hist.directoryPath).count
                + pattern.ranges(in: hist.record.source.displayName).count

            var bodyHits = 0
            var snippets: [UnifiedSessionMatchSnippet] = []

            if !hist.record.isRemote {
                let key = AgentHistorySearch.docKey(for: hist.record)
                let mtime = hist.record.lastModified.timeIntervalSince1970

                if freshKeys.contains(key), let ftsMatches {
                    let ftsHit = ftsMatches.contains(key)
                    if ftsHit || titleHits > 0 {
                        if ftsHit && structuredParseBudget > 0 {
                            structuredParseBudget -= 1
                            let messages = AgentSessionScanner.conversation(for: hist.record)
                            let extracted = UnifiedSearchHighlighter.extractSnippets(from: messages, pattern: pattern)
                            bodyHits = extracted.totalHits
                            snippets = extracted.snippets
                        } else if ftsHit, let body = indexDB.loadSearchDoc(docKey: key, mtime: mtime) {
                            let extracted = UnifiedSearchHighlighter.extractSnippets(fromBodyText: body, pattern: pattern)
                            bodyHits = extracted.totalHits
                            snippets = extracted.snippets
                        }
                    }
                } else if freshKeys.contains(key),
                          let persistedBody = indexDB.loadSearchDoc(docKey: key, mtime: mtime) {
                    if pattern.matches(persistedBody) {
                        if structuredParseBudget > 0 {
                            structuredParseBudget -= 1
                            let messages = AgentSessionScanner.conversation(for: hist.record)
                            let extracted = UnifiedSearchHighlighter.extractSnippets(from: messages, pattern: pattern)
                            bodyHits = extracted.totalHits
                            snippets = extracted.snippets
                        } else {
                            let extracted = UnifiedSearchHighlighter.extractSnippets(fromBodyText: persistedBody, pattern: pattern)
                            bodyHits = extracted.totalHits
                            snippets = extracted.snippets
                        }
                    }
                } else {
                    let messages = AgentSessionScanner.conversation(for: hist.record)
                    AgentSessionContentCache.shared.record(
                        hasConversation: AgentSessionContent.hasConversation(messages),
                        for: hist.record,
                        indexDatabase: indexDB
                    )
                    let body = AgentConversationSearch.document(for: messages)
                    pendingWrites.append(AdeckIndexDatabase.SearchDocRow(
                        docKey: key,
                        mtime: mtime,
                        bodyText: body
                    ))
                    if pendingWrites.count >= 32 {
                        indexDB.upsertSearchDocs(pendingWrites)
                        pendingWrites.removeAll(keepingCapacity: true)
                    }
                    if pattern.matches(body) {
                        let extracted = UnifiedSearchHighlighter.extractSnippets(from: messages, pattern: pattern)
                        bodyHits = extracted.totalHits
                        snippets = extracted.snippets
                    }
                }
            }

            let totalHits = titleHits + bodyHits
            if totalHits > 0 {
                matched.append(makeHistoryItem(
                    hist,
                    totalHits: totalHits,
                    titleMatched: titleHits > 0,
                    snippets: snippets
                ))
            }
        }

        if !pendingWrites.isEmpty {
            indexDB.upsertSearchDocs(pendingWrites)
        }
        return matched
    }

    private static func makeHistoryItem(
        _ hist: AgentSessionHistoryRecord,
        totalHits: Int,
        titleMatched: Bool,
        snippets: [UnifiedSessionMatchSnippet]
    ) -> UnifiedSessionSearchItem {
        let bodyHits = snippets.reduce(0) { $0 + $1.matchCount }
        let score = UnifiedSearchHighlighter.relevanceScore(
            bucket: .history,
            isActiveLive: false,
            titleMatched: titleMatched,
            bodyHits: bodyHits,
            lastModified: hist.record.lastModified
        )
        return UnifiedSessionSearchItem(
            id: "history:\(hist.id)",
            bucket: .history,
            title: hist.record.title.isEmpty ? hist.record.shortID : hist.record.title,
            directoryPath: hist.directoryPath,
            shortDirectory: UnifiedSessionSearchItem.shortDirectoryLabel(for: hist.directoryPath),
            sourceID: hist.record.source.id,
            sourceDisplayName: hist.record.source.displayName,
            lastModified: hist.record.lastModified,
            totalHits: totalHits,
            titleMatched: titleMatched,
            snippets: snippets,
            relevanceScore: score,
            payload: .agent(
                record: hist.record,
                directoryExists: hist.directoryExists,
                surfaceID: nil,
                isVisualAgent: false,
                liveStatus: .idle
            )
        )
    }
}

// MARK: - Visual Jump Router (Click Any Match -> Jump & Highlight)

@MainActor
enum UnifiedSessionJumpRouter {
    /// Opens the selected session visually and anchors straight to `snippet.turnID`
    /// with `query` and `options` pre-highlighted.
    static func openVisual(
        item: UnifiedSessionSearchItem,
        snippet: UnifiedSessionMatchSnippet? = nil,
        query: String,
        options: AgentSessionSearchOptions = AgentSessionSearchOptions(),
        anchorWindow: NSWindow? = nil
    ) {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetTurnID = snippet?.turnID ?? item.snippets.first?.turnID

        switch item.payload {
        case .bot(let summary, _, _):
            let resolvedID = AdeckDaemonStore.shared.resolvedConversationID(for: summary.id)
            if let ghostty = (NSApp.delegate as? AppDelegate)?.ghostty {
                AdeckDaemonWindowController.shared(ghostty).present(conversationID: resolvedID)
            }

        case .agent(let record, _, let surfaceID, _, _):
            if item.bucket == .running,
               let surfaceID,
               let surface = AgentSessionActions.liveSurface(
                   agentID: record.source.id,
                   sessionID: record.id,
                   liveSurfaceID: surfaceID
               ),
               let controller = surface.window?.windowController as? BaseTerminalController {
                surface.window?.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                controller.presentVisualAgentSession(
                    record: record,
                    workingDirectory: item.workingDirectoryIfExisting,
                    initialSearchQuery: trimmedQuery,
                    initialSearchOptions: options,
                    initialScrollToTurnID: targetTurnID,
                    targetSurfaceID: surface.id
                )
                return
            }

            AgentSessionDetailWindowController.present(
                record: record,
                workingDirectory: item.workingDirectoryIfExisting,
                initialSearchQuery: trimmedQuery,
                initialSearchOptions: options,
                initialScrollToTurnID: targetTurnID,
                over: anchorWindow ?? NSApp.currentEvent?.window ?? NSApp.keyWindow
            )
        }
    }

    /// Secondary action (`⌘↩`): focuses the live native terminal for running Agents,
    /// or resumes a historical session in a new terminal.
    static func performSecondaryAction(item: UnifiedSessionSearchItem) {
        switch item.payload {
        case .bot(let summary, _, _):
            if let ghostty = (NSApp.delegate as? AppDelegate)?.ghostty {
                AdeckDaemonWindowController.shared(ghostty).present(conversationID: summary.id)
            }

        case .agent(let record, _, let surfaceID, _, _):
            if item.bucket == .running {
                _ = AgentSessionActions.focusLiveSessionInTerminal(
                    agentID: record.source.id,
                    sessionID: record.id,
                    liveSurfaceID: surfaceID
                )
            } else {
                AgentSessionActions.resumeSession(
                    record,
                    workingDirectory: item.workingDirectoryIfExisting,
                    target: .newTerminal
                )
            }
        }
    }
}
#endif
