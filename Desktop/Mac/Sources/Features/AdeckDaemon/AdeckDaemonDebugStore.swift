#if os(macOS)
import Foundation

enum AdeckDaemonDebugNotificationKeys {
    static let openDebugPanelNotification = Notification.Name("dev.adeck.daemon.debugPanel.open")
}

/// Canonical coordinator (driver CLI) invocation snapshot owned by the Rust
/// `adeck-daemon` daemon engine and projected uniformly across Mac, Feishu, WeChat,
/// Cron, and CLI sessions.
struct AdeckDaemonCoordinatorDebugState: Decodable, Identifiable, Equatable, Sendable {
    enum Phase: String, Decodable, Equatable, Sendable {
        case idle
        case running
        case completed
        case failed
        case stopped
    }

    var id: String { runID }

    var runID: String
    var sessionID: String
    var sessionKey: String
    var sessionTitle: String
    var channelKind: String
    var channelID: String?
    var agentID: String?
    var coordinatorCLI: String
    var model: String?
    var workspacePath: String?
    var pid: Int?
    var resumed: Bool
    var phase: Phase
    var statusText: String?
    var promptPreview: String
    var lastError: String?
    var outputCharCount: Int
    var exitCode: Int?
    var startedAt: Date
    var updatedAt: Date
    var finishedAt: Date?

    var conversationID: String { sessionID }
    var isActive: Bool { phase == .running }

    var shortSessionID: String {
        String(sessionID.prefix(8))
    }

    var shortRunID: String {
        String(runID.prefix(8))
    }

    var workspaceBasename: String {
        guard let path = workspacePath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return "" }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty ? path : name
    }

    var channelDisplayLabel: String {
        switch channelKind.lowercased() {
        case "feishu_cli":
            return String(localized: "Feishu")
        case "wechat_claw":
            return String(localized: "WeChat")
        case "mac_client":
            return String(localized: "Mac")
        case "cron":
            return String(localized: "Cron")
        case "cli":
            return String(localized: "CLI")
        case "webhook":
            return String(localized: "Webhook")
        default:
            return channelKind.isEmpty ? String(localized: "Engine") : channelKind
        }
    }

    enum CodingKeys: String, CodingKey {
        case runID = "run_id"
        case sessionID = "session_id"
        case sessionKey = "session_key"
        case sessionTitle = "session_title"
        case channelKind = "channel_kind"
        case channelID = "channel_id"
        case agentID = "agent_id"
        case coordinatorCLI = "coordinator_cli"
        case model
        case workspacePath = "workspace_path"
        case pid
        case resumed
        case phase
        case statusText = "status_text"
        case promptPreview = "prompt_preview"
        case lastError = "last_error"
        case outputCharCount = "output_char_count"
        case exitCode = "exit_code"
        case startedAt = "started_at"
        case updatedAt = "updated_at"
        case finishedAt = "finished_at"
    }

    init(
        runID: String,
        sessionID: String,
        sessionKey: String = "",
        sessionTitle: String = "",
        channelKind: String = "mac_client",
        channelID: String? = nil,
        agentID: String? = nil,
        coordinatorCLI: String,
        model: String? = nil,
        workspacePath: String? = nil,
        pid: Int? = nil,
        resumed: Bool = false,
        phase: Phase,
        statusText: String? = nil,
        promptPreview: String = "",
        lastError: String? = nil,
        outputCharCount: Int = 0,
        exitCode: Int? = nil,
        startedAt: Date = Date(),
        updatedAt: Date = Date(),
        finishedAt: Date? = nil
    ) {
        self.runID = runID
        self.sessionID = sessionID
        self.sessionKey = sessionKey
        self.sessionTitle = sessionTitle
        self.channelKind = channelKind
        self.channelID = channelID
        self.agentID = agentID
        self.coordinatorCLI = coordinatorCLI
        self.model = model
        self.workspacePath = workspacePath
        self.pid = pid
        self.resumed = resumed
        self.phase = phase
        self.statusText = statusText
        self.promptPreview = promptPreview
        self.lastError = lastError
        self.outputCharCount = outputCharCount
        self.exitCode = exitCode
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.finishedAt = finishedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        runID = try c.decode(String.self, forKey: .runID)
        sessionID = try c.decode(String.self, forKey: .sessionID)
        sessionKey = (try? c.decodeIfPresent(String.self, forKey: .sessionKey)) ?? ""
        sessionTitle = (try? c.decodeIfPresent(String.self, forKey: .sessionTitle)) ?? ""
        channelKind = (try? c.decodeIfPresent(String.self, forKey: .channelKind)) ?? ""
        channelID = try? c.decodeIfPresent(String.self, forKey: .channelID)
        agentID = try? c.decodeIfPresent(String.self, forKey: .agentID)
        coordinatorCLI = (try? c.decodeIfPresent(String.self, forKey: .coordinatorCLI)) ?? "unknown"
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        workspacePath = try? c.decodeIfPresent(String.self, forKey: .workspacePath)
        pid = try? c.decodeIfPresent(Int.self, forKey: .pid)
        resumed = (try? c.decodeIfPresent(Bool.self, forKey: .resumed)) ?? false
        phase = (try? c.decode(Phase.self, forKey: .phase)) ?? .idle
        statusText = try? c.decodeIfPresent(String.self, forKey: .statusText)
        promptPreview = (try? c.decodeIfPresent(String.self, forKey: .promptPreview)) ?? ""
        lastError = try? c.decodeIfPresent(String.self, forKey: .lastError)
        outputCharCount = (try? c.decodeIfPresent(Int.self, forKey: .outputCharCount)) ?? 0
        exitCode = try? c.decodeIfPresent(Int.self, forKey: .exitCode)
        let startedRaw = try? c.decodeIfPresent(String.self, forKey: .startedAt)
        let updatedRaw = try? c.decodeIfPresent(String.self, forKey: .updatedAt)
        let finishedRaw = try? c.decodeIfPresent(String.self, forKey: .finishedAt)
        let now = Date()
        startedAt = startedRaw.flatMap(AdeckDaemonDebugPanelLogic.parseISO8601Date) ?? now
        updatedAt = updatedRaw.flatMap(AdeckDaemonDebugPanelLogic.parseISO8601Date) ?? startedAt
        finishedAt = finishedRaw.flatMap(AdeckDaemonDebugPanelLogic.parseISO8601Date)
    }
}

/// Rich sub-agent dispatch snapshot decoded directly from `GET /v1/dispatches`
/// and `GET /v1/dispatches/{id}` for debugging internal worker execution.
struct AdeckDaemonDebugDispatch: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let sessionID: String
    let projectID: String?
    let ticketID: String?
    let targetID: String
    let executor: String
    let model: String?
    let surface: String?
    let workspacePath: String
    let worktreePath: String?
    let runtimeHomePath: String?
    let tmuxSession: String?
    let cliSessionID: String?
    let pid: Int?
    let prompt: String?
    let attempt: Int?
    let state: String
    let currentTool: String?
    let progressNote: String?
    let stopReason: String?
    let exitCode: Int?
    let summary: String?
    let diffStat: String?
    let modifiedFiles: [String]?
    let tailOutput: String?
    let lastHeartbeatAt: String?
    let createdAt: String?
    let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, executor, model, surface, pid, prompt, attempt, state, summary
        case sessionID = "session_id"
        case projectID = "project_id"
        case ticketID = "ticket_id"
        case targetID = "target_id"
        case workspacePath = "workspace_path"
        case worktreePath = "worktree_path"
        case runtimeHomePath = "runtime_home_path"
        case tmuxSession = "tmux_session"
        case cliSessionID = "cli_session_id"
        case currentTool = "current_tool"
        case progressNote = "progress_note"
        case stopReason = "stop_reason"
        case exitCode = "exit_code"
        case diffStat = "diff_stat"
        case modifiedFiles = "modified_files"
        case tailOutput = "tail_output"
        case lastHeartbeatAt = "last_heartbeat_at"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    var isActiveState: Bool {
        switch state.lowercased() {
        case "running", "queued", "waiting", "waiting_approval", "waiting_question", "stalled", "starting":
            return true
        default:
            return false
        }
    }

    var workspaceBasename: String {
        let trimmed = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let name = URL(fileURLWithPath: trimmed).lastPathComponent
        return name.isEmpty ? trimmed : name
    }

    var shortID: String {
        String(id.prefix(8))
    }

    /// Disambiguated header title combining executor, model, target, and workspace.
    var disambiguatedTitle: String {
        var head = executor
        if let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            head += " (\(model))"
        }
        let folder = workspaceBasename
        if folder.isEmpty {
            return "\(head) · \(targetID)"
        }
        return "\(head) · \(targetID) · \(folder)"
    }
}

/// Categorized debug timeline entry captured from AdeckDaemon's daemon SSE stream
/// and local coordinator turn lifecycle.
enum AdeckDaemonDebugEventCategory: String, CaseIterable, Identifiable, Sendable {
    case all
    case dispatch
    case coordinator
    case hook
    case attention
    case other

    var id: String { rawValue }
}

struct AdeckDaemonDebugEvent: Identifiable, Equatable, Sendable {
    let id: UUID
    let seq: Int64?
    let timestamp: Date
    let eventType: String
    let category: AdeckDaemonDebugEventCategory
    let sessionID: String?
    let dispatchID: String?
    let targetID: String?
    let summary: String
    let rawJSON: String

    init(
        id: UUID = UUID(),
        seq: Int64?,
        timestamp: Date = Date(),
        eventType: String,
        category: AdeckDaemonDebugEventCategory,
        sessionID: String?,
        dispatchID: String?,
        targetID: String?,
        summary: String,
        rawJSON: String
    ) {
        self.id = id
        self.seq = seq
        self.timestamp = timestamp
        self.eventType = eventType
        self.category = category
        self.sessionID = sessionID
        self.dispatchID = dispatchID
        self.targetID = targetID
        self.summary = summary
        self.rawJSON = rawJSON
    }
}

/// Pure, testable logic for classifying, summarizing, sorting, and filtering
/// AdeckDaemon debug telemetry.
enum AdeckDaemonDebugPanelLogic {
    static let maxRetainedEvents = 200
    static let maxRetainedCoordinatorTurns = 50

    static func parseISO8601Date(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = withFrac.date(from: trimmed) {
            return parsed
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: trimmed)
    }

    static func category(for eventType: String) -> AdeckDaemonDebugEventCategory {
        let lower = eventType.lowercased()
        if lower.hasPrefix("dispatch.") || lower.contains("dispatch") || lower.hasPrefix("project.") {
            return .dispatch
        }
        if lower.hasPrefix("turn.") || lower.hasPrefix("coordinator.") || lower.hasPrefix("session.") || lower.hasPrefix("channel.") {
            return .coordinator
        }
        if lower.hasPrefix("hook.") {
            return .hook
        }
        if lower.hasPrefix("attention.") {
            return .attention
        }
        return .other
    }

    /// Parses an arbitrary daemon SSE frame into a concise, human-readable debug event.
    static func makeEvent(
        seq: Int64?,
        eventType: String,
        rawJSON: String,
        timestamp: Date = Date()
    ) -> AdeckDaemonDebugEvent {
        var sessionID: String?
        var dispatchID: String?
        var targetID: String?
        var summaryParts: [String] = []

        if let data = rawJSON.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let payload = (root["payload"] as? [String: Any]) ?? root
            sessionID = nonEmptyString(root["session_id"]) ?? nonEmptyString(payload["session_id"])
            dispatchID = nonEmptyString(root["dispatch_id"]) ?? nonEmptyString(payload["dispatch_id"])
                ?? nonEmptyString(payload["id"])
            targetID = nonEmptyString(root["target_id"]) ?? nonEmptyString(payload["target_id"])

            if let channelKind = nonEmptyString(payload["channel_kind"]) {
                summaryParts.append(channelKind)
            }
            if let executor = nonEmptyString(payload["executor"]) ?? nonEmptyString(payload["coordinator_cli"]) ?? nonEmptyString(payload["source"]) {
                summaryParts.append(executor)
            }
            if let state = nonEmptyString(payload["state"]) ?? nonEmptyString(payload["phase"]) ?? nonEmptyString(payload["status"]) {
                summaryParts.append(state)
            }
            if let tool = nonEmptyString(payload["current_tool"]) ?? nonEmptyString(payload["tool_name"]) ?? nonEmptyString(payload["tool"]) {
                summaryParts.append("tool=\(tool)")
            }
            if let note = nonEmptyString(payload["progress_note"])
                ?? nonEmptyString(payload["note"])
                ?? nonEmptyString(payload["message"])
                ?? nonEmptyString(payload["prompt_preview"])
                ?? nonEmptyString(payload["title"])
                ?? nonEmptyString(payload["error"])
                ?? nonEmptyString(payload["last_error"])
                ?? nonEmptyString(payload["summary"]) {
                summaryParts.append(compactSingleLine(note, limit: 120))
            }
        }

        let summary = summaryParts.isEmpty ? eventType : summaryParts.joined(separator: " · ")
        return AdeckDaemonDebugEvent(
            seq: seq,
            timestamp: timestamp,
            eventType: eventType,
            category: category(for: eventType),
            sessionID: sessionID,
            dispatchID: dispatchID,
            targetID: targetID,
            summary: summary,
            rawJSON: rawJSON
        )
    }

    /// Returns whether a daemon SSE event belongs to AdeckDaemon itself (coordinator,
    /// dispatched sub-agents, approvals, targets, etc.) rather than passive observation
    /// of unrelated host CLI sessions or high-frequency token deltas.
    static func shouldRecordDaemonEvent(_ event: AdeckDaemonDebugEvent) -> Bool {
        let lower = event.eventType.lowercased()
        if lower == "turn.delta" || lower.hasPrefix("passive_session.") {
            return false
        }
        if lower.hasPrefix("hook.") {
            let hasSession = !(event.sessionID?.isEmpty ?? true)
            let hasDispatch = !(event.dispatchID?.isEmpty ?? true)
            return hasSession || hasDispatch
        }
        return true
    }

    /// Appends an event to a newest-first ring buffer bounded at `maxCount`,
    /// deduplicating persisted daemon events by `seq`.
    static func appendEvent(
        _ event: AdeckDaemonDebugEvent,
        to existing: [AdeckDaemonDebugEvent],
        maxCount: Int = maxRetainedEvents
    ) -> [AdeckDaemonDebugEvent] {
        guard maxCount > 0 else { return [] }
        if let seq = event.seq, seq > 0,
           existing.contains(where: { $0.seq == seq }) {
            return existing
        }
        var next = [event]
        let keepCount = max(0, maxCount - 1)
        if existing.count > keepCount {
            next.append(contentsOf: existing.prefix(keepCount))
        } else {
            next.append(contentsOf: existing)
        }
        return next
    }

    /// Merges snapshot-hydrated persisted events with live SSE events, deduplicating by `seq`
    /// and returning newest-first order bounded at `maxCount`.
    static func mergeEvents(
        _ incoming: [AdeckDaemonDebugEvent],
        into existing: [AdeckDaemonDebugEvent],
        maxCount: Int = maxRetainedEvents
    ) -> [AdeckDaemonDebugEvent] {
        guard maxCount > 0 else { return [] }
        var seenSeqs = Set<Int64>()
        var combined: [AdeckDaemonDebugEvent] = []
        for event in existing + incoming {
            if let seq = event.seq, seq > 0 {
                if !seenSeqs.insert(seq).inserted {
                    continue
                }
            }
            combined.append(event)
        }
        combined.sort { lhs, rhs in
            if let lSeq = lhs.seq, let rSeq = rhs.seq, lSeq > 0, rSeq > 0, lSeq != rSeq {
                return lSeq > rSeq
            }
            return lhs.timestamp > rhs.timestamp
        }
        if combined.count > maxCount {
            return Array(combined.prefix(maxCount))
        }
        return combined
    }

    /// Sorts coordinator turns so active turns always appear above completed ones,
    /// breaking ties by newest update timestamp.
    static func sortedCoordinatorTurns(
        _ turns: [AdeckDaemonCoordinatorDebugState],
        scopedToSessionID sessionID: String?
    ) -> [AdeckDaemonCoordinatorDebugState] {
        let filtered: [AdeckDaemonCoordinatorDebugState]
        if let sessionID, !sessionID.isEmpty {
            filtered = turns.filter { $0.sessionID == sessionID }
        } else {
            filtered = turns
        }
        return filtered.sorted { lhs, rhs in
            if lhs.isActive != rhs.isActive {
                return lhs.isActive
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.runID > rhs.runID
        }
    }

    /// Upserts a coordinator turn snapshot by `runID` while preserving active turns
    /// and bounding retained history to `maxCount`.
    static func mergeCoordinatorTurn(
        _ updated: AdeckDaemonCoordinatorDebugState,
        into existing: [AdeckDaemonCoordinatorDebugState],
        maxCount: Int = maxRetainedCoordinatorTurns
    ) -> [AdeckDaemonCoordinatorDebugState] {
        var list = existing
        if let idx = list.firstIndex(where: { $0.runID == updated.runID }) {
            list[idx] = updated
        } else {
            list.insert(updated, at: 0)
        }
        let sorted = sortedCoordinatorTurns(list, scopedToSessionID: nil)
        if sorted.count > maxCount {
            return Array(sorted.prefix(maxCount))
        }
        return sorted
    }

    /// Applies a live daemon SSE `turn.*` event directly onto the projected coordinator turn list
    /// so every channel (Mac, Feishu, WeChat, Cron, CLI) updates in real time.
    static func applyCoordinatorEvent(
        eventType: String,
        rawJSON: String,
        to existing: [AdeckDaemonCoordinatorDebugState],
        now: Date = Date()
    ) -> [AdeckDaemonCoordinatorDebugState] {
        let lower = eventType.lowercased()
        guard lower.hasPrefix("turn."),
              let data = rawJSON.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return existing
        }
        let payload = (root["payload"] as? [String: Any]) ?? root

        // Full canonical snapshots emitted on turn.started / turn.completed / turn.error / turn.stopped.
        if lower == "turn.started" || lower == "turn.completed" || lower == "turn.error" || lower == "turn.stopped" {
            if let payloadData = try? JSONSerialization.data(withJSONObject: payload),
               let decoded = try? JSONDecoder().decode(AdeckDaemonCoordinatorDebugState.self, from: payloadData) {
                return mergeCoordinatorTurn(decoded, into: existing)
            }
        }

        let runID = nonEmptyString(payload["run_id"])
        let sessionID = nonEmptyString(root["session_id"]) ?? nonEmptyString(payload["session_id"])
        let targetIndex: Int? = {
            if let runID {
                return existing.firstIndex(where: { $0.runID == runID })
            }
            if let sessionID {
                return existing.firstIndex(where: { $0.sessionID == sessionID && $0.isActive })
                    ?? existing.firstIndex(where: { $0.sessionID == sessionID })
            }
            return nil
        }()

        var next = existing
        switch lower {
        case "turn.status":
            guard let status = nonEmptyString(payload["status"]) else { return existing }
            if let idx = targetIndex {
                next[idx].statusText = status
                if let cli = nonEmptyString(payload["coordinator_cli"]) {
                    next[idx].coordinatorCLI = cli
                }
                if let resumed = payload["resumed"] as? Bool {
                    next[idx].resumed = resumed
                }
                next[idx].updatedAt = now
                return sortedCoordinatorTurns(next, scopedToSessionID: nil)
            } else if let sessionID {
                let fallback = AdeckDaemonCoordinatorDebugState(
                    runID: runID ?? "sse-\(sessionID)",
                    sessionID: sessionID,
                    channelKind: nonEmptyString(payload["channel_kind"]) ?? "",
                    coordinatorCLI: nonEmptyString(payload["coordinator_cli"]) ?? "coordinator",
                    phase: .running,
                    statusText: status,
                    startedAt: now,
                    updatedAt: now
                )
                return mergeCoordinatorTurn(fallback, into: existing)
            }
        case "turn.delta":
            guard let idx = targetIndex else { return existing }
            if let accumulated = payload["accumulated_len"] as? Int {
                next[idx].outputCharCount = max(next[idx].outputCharCount, accumulated)
            } else if let delta = payload["delta"] as? String {
                next[idx].outputCharCount += delta.count
            }
            next[idx].updatedAt = now
            return next
        case "turn.reset":
            guard let idx = targetIndex else { return existing }
            next[idx].outputCharCount = 0
            next[idx].updatedAt = now
            return next
        case "turn.completed":
            guard let idx = targetIndex else { return existing }
            next[idx].phase = .completed
            next[idx].pid = nil
            next[idx].statusText = nil
            next[idx].exitCode = payload["exit_code"] as? Int ?? 0
            next[idx].updatedAt = now
            next[idx].finishedAt = now
            return sortedCoordinatorTurns(next, scopedToSessionID: nil)
        case "turn.error":
            guard let idx = targetIndex else { return existing }
            next[idx].phase = .failed
            next[idx].pid = nil
            next[idx].lastError = nonEmptyString(payload["error"]) ?? nonEmptyString(payload["last_error"])
            next[idx].updatedAt = now
            next[idx].finishedAt = now
            return sortedCoordinatorTurns(next, scopedToSessionID: nil)
        case "turn.stopped":
            guard let idx = targetIndex else { return existing }
            next[idx].phase = .stopped
            next[idx].pid = nil
            next[idx].statusText = nil
            next[idx].updatedAt = now
            next[idx].finishedAt = now
            return sortedCoordinatorTurns(next, scopedToSessionID: nil)
        default:
            break
        }
        return existing
    }

    /// Sorts dispatches so active/stalled sub-agents always appear above finished ones,
    /// breaking ties by newest update timestamp.
    static func sortedDispatches(
        _ dispatches: [AdeckDaemonDebugDispatch],
        scopedToSessionID sessionID: String?
    ) -> [AdeckDaemonDebugDispatch] {
        let filtered: [AdeckDaemonDebugDispatch]
        if let sessionID, !sessionID.isEmpty {
            filtered = dispatches.filter { $0.sessionID == sessionID }
        } else {
            filtered = dispatches
        }
        return filtered.sorted { lhs, rhs in
            if lhs.isActiveState != rhs.isActiveState {
                return lhs.isActiveState
            }
            let lhsTime = lhs.updatedAt ?? lhs.createdAt ?? ""
            let rhsTime = rhs.updatedAt ?? rhs.createdAt ?? ""
            if lhsTime != rhsTime {
                return lhsTime > rhsTime
            }
            return lhs.id > rhs.id
        }
    }

    static func filteredEvents(
        _ events: [AdeckDaemonDebugEvent],
        category: AdeckDaemonDebugEventCategory,
        searchQuery: String,
        scopedToSessionID sessionID: String?
    ) -> [AdeckDaemonDebugEvent] {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return events.filter { event in
            if category != .all && event.category != category {
                return false
            }
            if let sessionID, !sessionID.isEmpty,
               let eventSessionID = event.sessionID,
               !eventSessionID.isEmpty,
               eventSessionID != sessionID {
                return false
            }
            guard !trimmedQuery.isEmpty else { return true }
            return event.eventType.lowercased().contains(trimmedQuery)
                || event.summary.lowercased().contains(trimmedQuery)
                || (event.dispatchID?.lowercased().contains(trimmedQuery) ?? false)
                || (event.targetID?.lowercased().contains(trimmedQuery) ?? false)
                || event.rawJSON.lowercased().contains(trimmedQuery)
        }
    }

    private static func nonEmptyString(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func compactSingleLine(_ text: String, limit: Int) -> String {
        let singleLine = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > limit else { return singleLine }
        return String(singleLine.prefix(limit)) + "…"
    }
}

/// Single observable telemetry store projecting canonical AdeckDaemon runtime state
/// directly from the headless Rust `adeck-daemon` daemon (`GET /v1/debug/snapshot` + SSE).
/// Polls rich snapshot state only while the panel is visible
/// (zero background timer work when closed or when the Debug Panel setting is off).
@MainActor
final class AdeckDaemonDebugStore: ObservableObject {
    static let shared = AdeckDaemonDebugStore()

    @Published private(set) var coordinatorTurns: [AdeckDaemonCoordinatorDebugState] = []
    @Published private(set) var dispatches: [AdeckDaemonDebugDispatch] = []
    @Published private(set) var detailedDispatchesByID: [String: AdeckDaemonDebugDispatch] = [:]
    @Published private(set) var events: [AdeckDaemonDebugEvent] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastRefreshedAt: Date?
    @Published private(set) var lastFetchError: String?

    private let client = AdeckDaemonClient()
    private var visibleConsumers: Set<UUID> = []
    private var pollTask: Task<Void, Never>?
    private var detailFetchTasks: [String: Task<Void, Never>] = [:]

    /// Most relevant coordinator turn (active turn first, otherwise most recent).
    var coordinator: AdeckDaemonCoordinatorDebugState? {
        coordinatorTurns.first
    }

    var activeCoordinatorCount: Int {
        coordinatorTurns.filter(\.isActive).count
    }

    var activeSubAgentCount: Int {
        dispatches.filter(\.isActiveState).count
    }

    /// Total active work across internal coordinator turns and dispatched sub-agents.
    var activeWorkCount: Int {
        activeCoordinatorCount + activeSubAgentCount
    }

    // MARK: - Visibility-Driven Polling

    func registerVisibleConsumer(_ id: UUID) {
        let wasEmpty = visibleConsumers.isEmpty
        visibleConsumers.insert(id)
        if wasEmpty {
            startPolling()
        }
        refreshNow()
    }

    func unregisterVisibleConsumer(_ id: UUID) {
        visibleConsumers.remove(id)
        if visibleConsumers.isEmpty {
            stopPolling()
        }
    }

    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self, !self.visibleConsumers.isEmpty else { break }
                await self.refreshAsync()
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        for task in detailFetchTasks.values {
            task.cancel()
        }
        detailFetchTasks.removeAll()
    }

    // MARK: - Refresh & Detail Fetch

    func refreshNow() {
        Task { @MainActor [weak self] in
            await self?.refreshAsync()
        }
    }

    func refreshAsync() async {
        guard AdeckDaemonSupervisor.shared.status.isRunning else {
            lastFetchError = nil
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }

        do {
            do {
                let snapshotData = try await client.fetchDebugData("/v1/debug/snapshot")
                try applyDebugSnapshotData(snapshotData)
            } catch {
                // Backward-compatible fallback for an older running daemon that predates `/v1/debug/snapshot`.
                let dispatchesData = try await client.fetchDebugData("/v1/dispatches")
                struct DispatchListEnvelope: Decodable { let dispatches: [AdeckDaemonDebugDispatch] }
                let decodedDispatches = try JSONDecoder().decode(
                    DispatchListEnvelope.self,
                    from: dispatchesData
                ).dispatches
                dispatches = decodedDispatches
            }

            // Keep cached per-dispatch detail fresh for currently active expanded dispatches.
            let activeDetailIDs = dispatches
                .filter { $0.isActiveState && detailedDispatchesByID[$0.id] != nil }
                .map(\.id)
            for id in activeDetailIDs {
                fetchDispatchDetail(id: id)
            }

            lastRefreshedAt = Date()
            lastFetchError = nil
        } catch {
            lastFetchError = error.localizedDescription
        }
    }

    private func applyDebugSnapshotData(_ data: Data) throws {
        struct DebugSnapshotEnvelope: Decodable {
            let coordinatorTurns: [AdeckDaemonCoordinatorDebugState]
            let dispatches: [AdeckDaemonDebugDispatch]

            enum CodingKeys: String, CodingKey {
                case coordinatorTurns = "coordinator_turns"
                case dispatches
            }
        }

        let decoded = try JSONDecoder().decode(DebugSnapshotEnvelope.self, from: data)
        coordinatorTurns = AdeckDaemonDebugPanelLogic.sortedCoordinatorTurns(
            decoded.coordinatorTurns,
            scopedToSessionID: nil
        )
        dispatches = decoded.dispatches

        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rawEvents = root["recent_events"] as? [[String: Any]] {
            let hydrated: [AdeckDaemonDebugEvent] = rawEvents.compactMap { item in
                guard let eventType = item["event_type"] as? String else { return nil }
                let seq = (item["seq"] as? NSNumber)?.int64Value
                let createdAt = (item["created_at"] as? String)
                    .flatMap(AdeckDaemonDebugPanelLogic.parseISO8601Date) ?? Date()
                let rawJSON: String = {
                    guard let jsonData = try? JSONSerialization.data(withJSONObject: item, options: [.sortedKeys]),
                          let text = String(data: jsonData, encoding: .utf8) else {
                        return "{}"
                    }
                    return text
                }()
                let entry = AdeckDaemonDebugPanelLogic.makeEvent(
                    seq: seq,
                    eventType: eventType,
                    rawJSON: rawJSON,
                    timestamp: createdAt
                )
                return AdeckDaemonDebugPanelLogic.shouldRecordDaemonEvent(entry) ? entry : nil
            }
            if !hydrated.isEmpty {
                events = AdeckDaemonDebugPanelLogic.mergeEvents(hydrated, into: events)
            }
        }
    }

    func fetchDispatchDetail(id: String) {
        detailFetchTasks[id]?.cancel()
        detailFetchTasks[id] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.detailFetchTasks[id] = nil }
            guard AdeckDaemonSupervisor.shared.status.isRunning else { return }
            struct Envelope: Decodable { let dispatch: AdeckDaemonDebugDispatch }
            if let data = try? await self.client.fetchDebugData("/v1/dispatches/\(id)"),
               let decoded = try? JSONDecoder().decode(Envelope.self, from: data) {
                self.detailedDispatchesByID[id] = decoded.dispatch
            }
        }
    }

    func mergedDispatch(_ summary: AdeckDaemonDebugDispatch) -> AdeckDaemonDebugDispatch {
        guard let detail = detailedDispatchesByID[summary.id] else { return summary }
        // Prefer detail for tailOutput / prompt / diffStat, while keeping fresher state if summary updated later.
        let summaryUpdated = summary.updatedAt ?? ""
        let detailUpdated = detail.updatedAt ?? ""
        if summaryUpdated > detailUpdated && detail.tailOutput != nil {
            return AdeckDaemonDebugDispatch(
                id: summary.id,
                sessionID: summary.sessionID,
                projectID: summary.projectID ?? detail.projectID,
                ticketID: summary.ticketID ?? detail.ticketID,
                targetID: summary.targetID,
                executor: summary.executor,
                model: summary.model ?? detail.model,
                surface: summary.surface ?? detail.surface,
                workspacePath: summary.workspacePath,
                worktreePath: summary.worktreePath ?? detail.worktreePath,
                runtimeHomePath: summary.runtimeHomePath ?? detail.runtimeHomePath,
                tmuxSession: summary.tmuxSession ?? detail.tmuxSession,
                cliSessionID: summary.cliSessionID ?? detail.cliSessionID,
                pid: summary.pid ?? detail.pid,
                prompt: summary.prompt ?? detail.prompt,
                attempt: summary.attempt ?? detail.attempt,
                state: summary.state,
                currentTool: summary.currentTool ?? detail.currentTool,
                progressNote: summary.progressNote ?? detail.progressNote,
                stopReason: summary.stopReason ?? detail.stopReason,
                exitCode: summary.exitCode ?? detail.exitCode,
                summary: summary.summary ?? detail.summary,
                diffStat: summary.diffStat ?? detail.diffStat,
                modifiedFiles: summary.modifiedFiles ?? detail.modifiedFiles,
                tailOutput: summary.tailOutput ?? detail.tailOutput,
                lastHeartbeatAt: summary.lastHeartbeatAt ?? detail.lastHeartbeatAt,
                createdAt: summary.createdAt ?? detail.createdAt,
                updatedAt: summary.updatedAt ?? detail.updatedAt
            )
        }
        return detail
    }

    func clearEvents() {
        events = []
    }

    // MARK: - Telemetry Recording (Single Source of Truth from Rust Daemon SSE)

    func recordDaemonEvent(_ event: AdeckDaemonClient.DaemonEvent) {
        let lowerType = event.eventType.lowercased()
        if lowerType.hasPrefix("passive_session.") {
            return
        }

        // Update canonical coordinator turn snapshots in real time for all channels
        // (Mac, Feishu, WeChat, Cron, CLI), including streaming token counts.
        if lowerType.hasPrefix("turn.") {
            coordinatorTurns = AdeckDaemonDebugPanelLogic.applyCoordinatorEvent(
                eventType: event.eventType,
                rawJSON: event.rawJSON,
                to: coordinatorTurns
            )
        }

        // High-frequency token deltas update the turn's live character counter above,
        // but are omitted from the human-readable event timeline.
        if lowerType == "turn.delta" {
            return
        }

        let entry = AdeckDaemonDebugPanelLogic.makeEvent(
            seq: event.seq,
            eventType: event.eventType,
            rawJSON: event.rawJSON
        )
        guard AdeckDaemonDebugPanelLogic.shouldRecordDaemonEvent(entry) else {
            return
        }
        events = AdeckDaemonDebugPanelLogic.appendEvent(entry, to: events)

        let shouldRefreshSnapshot = entry.category == .dispatch
            || entry.category == .hook
            || lowerType == "turn.started"
            || lowerType == "turn.completed"
            || lowerType == "turn.error"
            || lowerType == "turn.stopped"
            || lowerType == "channel.inbound"
        if !visibleConsumers.isEmpty && shouldRefreshSnapshot {
            refreshNow()
        }
    }
}

#endif
