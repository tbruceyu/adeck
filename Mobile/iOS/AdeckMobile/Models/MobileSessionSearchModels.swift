import Foundation
import SwiftUI

// MARK: - E2EE `sessions.search` Protocol Models

enum MobileSessionSearchScope: String, CaseIterable, Identifiable, Sendable {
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
}

struct RemoteUnifiedSessionSnippet: Codable, Identifiable, Equatable, Sendable {
    let turn_index: Int
    let role: String
    let excerpt: String
    let match_count: Int
    let timestamp_ms: Int64?

    var id: String { "\(turn_index)::\(role)::\(excerpt.prefix(24))" }

    var roleBadgeTitle: String {
        switch role.lowercased() {
        case "user": return String(localized: "Prompt")
        case "assistant": return String(localized: "Reply")
        case "tool": return String(localized: "Tool")
        case "diff": return String(localized: "Diff")
        case "bot": return String(localized: "Bot")
        case "title": return String(localized: "Title")
        default: return String(localized: "Reply")
        }
    }

    var isMonospacedCode: Bool {
        let lower = role.lowercased()
        return lower == "tool" || lower == "diff"
    }
}

struct RemoteUnifiedSessionSearchEntry: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let bucket: String
    let kind: String
    let source: String
    let surface_mode: String
    let live_status: String
    let title: String
    let directory_path: String
    let short_directory: String
    let bot_id: String?
    let bot_name: String?
    let surface_id: String?
    let terminal_id: String?
    let transcript_path: String?
    let last_modified_ms: Int64
    let total_hits: Int
    let title_matched: Bool
    let snippets: [RemoteUnifiedSessionSnippet]

    var uniqueKey: String { "\(bucket)::\(source)::\(id)" }

    var lastModifiedDate: Date {
        Date(timeIntervalSince1970: TimeInterval(last_modified_ms) / 1000.0)
    }

    var isWorking: Bool { live_status == "working" }
    var isAttention: Bool { live_status == "attention" }
    var isTerminalMode: Bool { surface_mode == "terminal" && kind == "agent" }

    var inlineTagLabel: String {
        if bucket == "bot" {
            let trimmed = bot_name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? (bot_id ?? "Bot") : trimmed
        }
        return short_directory
    }

    var sourceDisplayName: String {
        switch source.lowercased() {
        case "claude", "claude-code": return "Claude Code"
        case "codex": return "Codex"
        case "cursor", "cursor-cli", "cursor-agent": return "Cursor"
        case "antigravity", "agy": return "Antigravity"
        case "gemini", "gemini-cli": return "Gemini"
        case "opencode": return "OpenCode"
        case "traecli", "trae": return "TRAE"
        case "bot": return bot_name ?? "Bot"
        default: return source.isEmpty ? "Agent" : source.capitalized
        }
    }

    func toHistorySummary() -> RemoteHistorySessionSummary {
        RemoteHistorySessionSummary(
            session_id: id,
            source: source,
            display_name: sourceDisplayName,
            title: title,
            cwd: directory_path,
            last_modified_secs: last_modified_ms / 1000,
            transcript_path: transcript_path,
            supports_resume: true
        )
    }
}

struct RemoteUnifiedSessionSearchResponse: Codable, Equatable, Sendable {
    let query: String
    let scope: String
    let total_count: Int
    let items: [RemoteUnifiedSessionSearchEntry]

    var bucketCounts: (total: Int, running: Int, bot: Int, history: Int) {
        var running = 0
        var bot = 0
        var history = 0
        for item in items {
            switch item.bucket {
            case "running": running += 1
            case "bot": bot += 1
            default: history += 1
            }
        }
        return (running + bot + history, running, bot, history)
    }

    func items(for scope: MobileSessionSearchScope) -> [RemoteUnifiedSessionSearchEntry] {
        switch scope {
        case .all: return items
        case .running: return items.filter { $0.bucket == "running" }
        case .bot: return items.filter { $0.bucket == "bot" }
        case .history: return items.filter { $0.bucket == "history" }
        }
    }
}

// MARK: - Pure Highlighting, Local Fallback Search & In-Thread Match Resolution

enum MobileSearchHighlighter {
    /// Highlights all case-insensitive occurrences of `query` in `text` using `Theme.accent`.
    static func highlightedAttributedString(
        _ text: String,
        query: String,
        baseColor: Color? = nil
    ) -> AttributedString {
        var result = AttributedString(text)
        if let baseColor {
            result.foregroundColor = baseColor
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, !text.isEmpty else { return result }

        var searchStart = text.startIndex
        var count = 0
        while count < 32,
              searchStart < text.endIndex,
              let range = text.range(
                  of: needle,
                  options: [.caseInsensitive, .diacriticInsensitive],
                  range: searchStart..<text.endIndex
              ) {
            if let attrRange = Range(range, in: result) {
                result[attrRange].backgroundColor = Theme.accent.opacity(0.24)
                result[attrRange].foregroundColor = Theme.accentForeground
                result[attrRange].inlinePresentationIntent = .stronglyEmphasized
            }
            searchStart = range.upperBound
            count += 1
        }
        return result
    }

    /// Extracts a compact single-line keyword-in-context excerpt and match count.
    static func extractSnippet(
        from text: String,
        query: String,
        radius: Int = 34
    ) -> (excerpt: String, count: Int)? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, !text.isEmpty else { return nil }

        var firstRange: Range<String.Index>?
        var total = 0
        var cursor = text.startIndex
        while cursor < text.endIndex,
              let found = text.range(
                  of: needle,
                  options: [.caseInsensitive, .diacriticInsensitive],
                  range: cursor..<text.endIndex
              ) {
            if firstRange == nil { firstRange = found }
            total += 1
            cursor = found.upperBound
        }
        guard let first = firstRange else { return nil }

        let start = text.index(first.lowerBound, offsetBy: -radius, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(first.upperBound, offsetBy: radius + 24, limitedBy: text.endIndex) ?? text.endIndex
        let collapsed = String(text[start..<end])
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        let prefix = start > text.startIndex ? "…" : ""
        let suffix = end < text.endIndex ? "…" : ""
        return ("\(prefix)\(collapsed)\(suffix)", total)
    }

    static func shortDirectoryLabel(for path: String?) -> String {
        let trimmed = (path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let stripped = trimmed.hasSuffix("/") && trimmed.count > 1
            ? String(trimmed.dropLast())
            : trimmed
        return (stripped as NSString).lastPathComponent
    }

    /// Instant on-device search over cached live Agents, Bots, and archived history
    /// (provides frame-0 results while E2EE `sessions.search` runs, and seamless
    /// fallback when offline or talking to an older daemon).
    static func localFallbackSearch(
        query rawQuery: String,
        deviceID: String?,
        liveAgents: [RemoteAgent],
        botSessions: [BotConversationSummary],
        botProfiles: [RemoteBotProfile],
        archivedSessions: [SavedAgentSessionRecord]
    ) -> RemoteUnifiedSessionSearchResponse {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let scopedAgents = deviceID.map { id in liveAgents.filter { $0.device_id == id } } ?? liveAgents
        let botNameByID = Dictionary(uniqueKeysWithValues: botProfiles.map { ($0.id, $0.displayName) })

        var entries: [(entry: RemoteUnifiedSessionSearchEntry, score: Int)] = []

        // 1. Live running Agents
        for agent in scopedAgents {
            let title = agent.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? agent.display_name
                : agent.title
            let cwd = agent.cwd ?? ""
            let shortDir = shortDirectoryLabel(for: cwd)
            let liveStatus: String = switch agent.status {
            case .running, .processing: "working"
            case .waitingApproval, .waitingQuestion: "attention"
            case .idle: "idle"
            }
            let modifiedDate = parseISO8601(agent.last_activity)
            let modifiedMs = Int64((modifiedDate == .distantPast ? Date() : modifiedDate).timeIntervalSince1970 * 1000.0)

            var snippets: [RemoteUnifiedSessionSnippet] = []
            var titleHits = 0
            var bodyHits = 0

            if query.isEmpty {
                if let preview = agent.last_assistant_message?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !preview.isEmpty {
                    snippets.append(RemoteUnifiedSessionSnippet(
                        turn_index: 1,
                        role: "assistant",
                        excerpt: String(preview.prefix(110)),
                        match_count: 0,
                        timestamp_ms: modifiedMs
                    ))
                } else if let prompt = agent.last_user_prompt?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !prompt.isEmpty {
                    snippets.append(RemoteUnifiedSessionSnippet(
                        turn_index: 1,
                        role: "user",
                        excerpt: String(prompt.prefix(110)),
                        match_count: 0,
                        timestamp_ms: modifiedMs
                    ))
                }
            } else {
                titleHits = countMatches(in: title, query: query)
                    + countMatches(in: cwd, query: query)
                    + countMatches(in: agent.display_name, query: query)

                if let prompt = agent.last_user_prompt,
                   let (excerpt, count) = extractSnippet(from: prompt, query: query) {
                    bodyHits += count
                    snippets.append(RemoteUnifiedSessionSnippet(
                        turn_index: 1,
                        role: "user",
                        excerpt: excerpt,
                        match_count: count,
                        timestamp_ms: modifiedMs
                    ))
                }
                if let reply = agent.last_assistant_message,
                   let (excerpt, count) = extractSnippet(from: reply, query: query) {
                    bodyHits += count
                    snippets.append(RemoteUnifiedSessionSnippet(
                        turn_index: 1,
                        role: "assistant",
                        excerpt: excerpt,
                        match_count: count,
                        timestamp_ms: modifiedMs
                    ))
                }
                if titleHits == 0 && bodyHits == 0 {
                    continue
                }
            }

            let score = 100_000 + (titleHits > 0 ? 10_000 : 0) + min(bodyHits, 12) * 600
            entries.append((
                RemoteUnifiedSessionSearchEntry(
                    id: agent.session_id,
                    bucket: "running",
                    kind: "agent",
                    source: agent.source,
                    surface_mode: agent.terminal_id == nil ? "visual" : "terminal",
                    live_status: liveStatus,
                    title: title,
                    directory_path: cwd,
                    short_directory: shortDir,
                    bot_id: nil,
                    bot_name: nil,
                    surface_id: agent.terminal_id,
                    terminal_id: agent.terminal_id,
                    transcript_path: agent.transcript_path,
                    last_modified_ms: modifiedMs,
                    total_hits: titleHits + bodyHits,
                    title_matched: titleHits > 0,
                    snippets: snippets
                ),
                score
            ))
        }

        // 2. Bots
        for session in botSessions where session.message_count > 0 || session.has_active_run || !(session.title ?? "").isEmpty {
            let botID = session.effectiveBotID
            let botName = botNameByID[botID] ?? botID.capitalized
            let rawTitle = (session.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.isEmpty
                ? ((session.preview ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? botName
                    : String((session.preview ?? "").prefix(80)))
                : rawTitle
            let isActive = session.has_active_run && (session.active_run_state?.isActive == true)
            let liveStatus = isActive
                ? (session.active_run_state?.requiresConfiguration == true ? "attention" : "working")
                : "idle"
            let modifiedMs = Int64(parseISO8601(session.updated_at ?? session.created_at).timeIntervalSince1970 * 1000.0)

            var snippets: [RemoteUnifiedSessionSnippet] = []
            var titleHits = 0
            var bodyHits = 0

            if query.isEmpty {
                if let preview = session.preview?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !preview.isEmpty {
                    snippets.append(RemoteUnifiedSessionSnippet(
                        turn_index: 1,
                        role: "bot",
                        excerpt: String(preview.prefix(110)),
                        match_count: 0,
                        timestamp_ms: modifiedMs
                    ))
                }
            } else {
                titleHits = countMatches(in: title, query: query) + countMatches(in: botName, query: query)
                if let preview = session.preview,
                   let (excerpt, count) = extractSnippet(from: preview, query: query) {
                    bodyHits += count
                    snippets.append(RemoteUnifiedSessionSnippet(
                        turn_index: 1,
                        role: "bot",
                        excerpt: excerpt,
                        match_count: count,
                        timestamp_ms: modifiedMs
                    ))
                }
                if titleHits == 0 && bodyHits == 0 {
                    continue
                }
            }

            let score = (isActive ? 60_000 : 30_000) + (titleHits > 0 ? 10_000 : 0) + min(bodyHits, 12) * 600
            entries.append((
                RemoteUnifiedSessionSearchEntry(
                    id: session.id,
                    bucket: "bot",
                    kind: "bot",
                    source: "bot",
                    surface_mode: "bot",
                    live_status: liveStatus,
                    title: title,
                    directory_path: "",
                    short_directory: botName,
                    bot_id: botID,
                    bot_name: botName,
                    surface_id: nil,
                    terminal_id: nil,
                    transcript_path: nil,
                    last_modified_ms: modifiedMs,
                    total_hits: titleHits + bodyHits,
                    title_matched: titleHits > 0,
                    snippets: snippets
                ),
                score
            ))
        }

        // 3. Historical Agent Sessions
        let liveSessionIDs = Set(scopedAgents.map(\.session_id))
        for record in archivedSessions where !liveSessionIDs.contains(record.sessionID) {
            let agent = record.agent
            let title = agent.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? record.sessionID
                : agent.title
            let cwd = agent.cwd ?? ""
            let shortDir = shortDirectoryLabel(for: cwd)
            let modifiedMs = Int64(record.lastSeenLiveAt.timeIntervalSince1970 * 1000.0)

            var snippets: [RemoteUnifiedSessionSnippet] = []
            var titleHits = 0
            var bodyHits = 0

            if !query.isEmpty {
                titleHits = countMatches(in: title, query: query)
                    + countMatches(in: cwd, query: query)
                    + countMatches(in: agent.display_name, query: query)
                if let reply = agent.last_assistant_message,
                   let (excerpt, count) = extractSnippet(from: reply, query: query) {
                    bodyHits += count
                    snippets.append(RemoteUnifiedSessionSnippet(
                        turn_index: 1,
                        role: "assistant",
                        excerpt: excerpt,
                        match_count: count,
                        timestamp_ms: modifiedMs
                    ))
                }
                if titleHits == 0 && bodyHits == 0 {
                    continue
                }
            }

            let score = (titleHits > 0 ? 10_000 : 0) + min(bodyHits, 12) * 600
            entries.append((
                RemoteUnifiedSessionSearchEntry(
                    id: record.sessionID,
                    bucket: "history",
                    kind: "agent",
                    source: agent.source,
                    surface_mode: "terminal",
                    live_status: "idle",
                    title: title,
                    directory_path: cwd,
                    short_directory: shortDir,
                    bot_id: nil,
                    bot_name: nil,
                    surface_id: nil,
                    terminal_id: nil,
                    transcript_path: agent.transcript_path,
                    last_modified_ms: modifiedMs,
                    total_hits: titleHits + bodyHits,
                    title_matched: titleHits > 0,
                    snippets: snippets
                ),
                score
            ))
        }

        entries.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.entry.last_modified_ms > rhs.entry.last_modified_ms
        }

        let sliced = Array(entries.prefix(60).map(\.entry))
        return RemoteUnifiedSessionSearchResponse(
            query: query,
            scope: "all",
            total_count: entries.count,
            items: sliced
        )
    }

    /// Finds every rendered thread entry inside `CodexThreadDetailView` that contains `query`
    /// so the conversation hit stepper can jump smoothly across all matches.
    static func matchingEntryIDs(
        in entries: [RenderedThreadEntry],
        query rawQuery: String
    ) -> [String] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return entries.compactMap { entry in
            entryMatches(entry, query: query) ? entry.id : nil
        }
    }

    private static func entryMatches(_ entry: RenderedThreadEntry, query: String) -> Bool {
        switch entry.kind {
        case .userPrompt(let text):
            return text.localizedCaseInsensitiveContains(query)
        case .optimisticUserPrompt(_, let text, _, _, _):
            return text.localizedCaseInsensitiveContains(query)
        case .assistantMessage(let text, _, _, _):
            return text.localizedCaseInsensitiveContains(query)
        case .toolGroup(let steps, _, _):
            return steps.contains { step in
                step.title.localizedCaseInsensitiveContains(query)
                    || (step.subtitle?.localizedCaseInsensitiveContains(query) ?? false)
                    || step.input.localizedCaseInsensitiveContains(query)
                    || (step.output?.localizedCaseInsensitiveContains(query) ?? false)
            }
        case .changedFiles(let diffs):
            return diffs.contains { diff in
                diff.file_path.localizedCaseInsensitiveContains(query)
                    || diff.patch.localizedCaseInsensitiveContains(query)
            }
        case .taskChecklist(let checklist, _):
            return checklist.steps.contains { $0.title.localizedCaseInsensitiveContains(query) }
        case .liveActivity(let toolName, let detail):
            return toolName.localizedCaseInsensitiveContains(query)
                || (detail?.localizedCaseInsensitiveContains(query) ?? false)
        case .pendingReply:
            return false
        }
    }

    private static func countMatches(in text: String, query: String) -> Int {
        guard !text.isEmpty, !query.isEmpty else { return 0 }
        var count = 0
        var cursor = text.startIndex
        while cursor < text.endIndex,
              let range = text.range(
                  of: query,
                  options: [.caseInsensitive, .diacriticInsensitive],
                  range: cursor..<text.endIndex
              ) {
            count += 1
            cursor = range.upperBound
        }
        return count
    }

    private static func parseISO8601(_ raw: String?) -> Date {
        guard let raw, !raw.isEmpty else { return .distantPast }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        return ISO8601DateFormatter().date(from: raw) ?? .distantPast
    }
}
