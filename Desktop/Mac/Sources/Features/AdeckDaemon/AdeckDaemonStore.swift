#if os(macOS)
import AppKit
import AdeckCore
import AdeckHUD
import Combine
import Foundation

/// Isolated observable streaming state supporting concurrent active turns across
/// multiple Bot sessions simultaneously. Kept separate from `AdeckDaemonStore.snapshot`
/// so 60fps incremental token reveals update only live streaming views instead of
/// re-diffing the sidebar, composer, and historical transcript.
@MainActor
final class AdeckDaemonStreamingBuffer: ObservableObject {
    struct StreamSlot {
        let conversationID: String
        var runID: String
        var targetText: String = ""
        var revealedUTF8Offset: Int = 0
        var displayedText: String = ""
        var statusText: String?
        var activities: [AdeckDaemonToolActivity] = []
        var usage: AdeckDaemonTokenUsage?
        var isStreaming: Bool = true
        var renderRevision: UInt64 = 0
    }

    @Published private(set) var activeConversationID: String?
    @Published private(set) var activeRunID: String?
    @Published private(set) var displayedText: String = ""
    @Published private(set) var statusText: String?
    @Published private(set) var activities: [AdeckDaemonToolActivity] = []
    @Published private(set) var usage: AdeckDaemonTokenUsage?
    @Published private(set) var isStreaming: Bool = false
    @Published private(set) var activeStreamingIDs: Set<String> = []
    @Published private(set) var renderRevision: UInt64 = 0

    private static let maxLiveActivities = 60

    private var slots: [String: StreamSlot] = [:]
    private var primaryConversationID: String?
    private var revealTimer: DispatchSourceTimer?
    private var activeIntervalMs: Int = 16

    struct RevealCadence: Equatable, Sendable {
        let graphemesPerFrame: Int
        let intervalMs: Int
    }

    /// Computes an adaptive reveal step and frame interval that keeps small deltas
    /// gliding smoothly at ~60fps while draining bursty chunks in ~150ms and
    /// scaling frame cadence on very large Markdown responses to bound CPU usage.
    nonisolated static func revealCadence(
        remainingUTF8Bytes: Int,
        totalUTF8Bytes: Int
    ) -> RevealCadence {
        let intervalMs: Int
        if totalUTF8Bytes < 4_000 {
            intervalMs = 16
        } else if totalUTF8Bytes < 12_000 {
            intervalMs = 24
        } else if totalUTF8Bytes < 28_000 {
            intervalMs = 33
        } else {
            intervalMs = 50
        }

        let graphemes: Int
        if remainingUTF8Bytes <= 6 {
            graphemes = 6
        } else if remainingUTF8Bytes <= 24 {
            graphemes = 3
        } else if remainingUTF8Bytes <= 96 {
            graphemes = 6
        } else {
            graphemes = max(8, remainingUTF8Bytes / 10)
        }
        return RevealCadence(graphemesPerFrame: graphemes, intervalMs: intervalMs)
    }

    /// Advances a valid UTF-8 byte offset by up to `maxGraphemes` grapheme clusters
    /// in O(maxGraphemes) time using O(1) UTF-8 index addressing.
    nonisolated static func advanceUTF8Offset(
        in text: String,
        from utf8Offset: Int,
        byGraphemes maxGraphemes: Int
    ) -> Int {
        let total = text.utf8.count
        guard utf8Offset < total, maxGraphemes > 0 else { return total }
        let startUTF8 = text.utf8.index(text.utf8.startIndex, offsetBy: utf8Offset)
        var cursor = startUTF8.samePosition(in: text) ?? text.startIndex
        var stepped = 0
        while cursor < text.endIndex && stepped < maxGraphemes {
            cursor = text.index(after: cursor)
            stepped += 1
        }
        return text.utf8.distance(from: text.utf8.startIndex, to: cursor.samePosition(in: text.utf8) ?? text.utf8.endIndex)
    }

    var activeStreamingConversationIDs: Set<String> {
        Set(slots.values.filter(\.isStreaming).map(\.conversationID))
    }

    var hasAnyStreaming: Bool {
        slots.values.contains(where: \.isStreaming)
    }

    var hasVisibleContent: Bool {
        hasVisibleContent(for: activeConversationID)
    }

    func matches(conversationID: String?) -> Bool {
        guard let conversationID else { return false }
        return slots[conversationID] != nil
    }

    func isStreaming(conversationID: String?) -> Bool {
        guard let conversationID else { return false }
        return slots[conversationID]?.isStreaming == true
    }

    func activeRunID(for conversationID: String?) -> String? {
        guard let conversationID else { return nil }
        return slots[conversationID]?.runID
    }

    func displayedText(for conversationID: String?) -> String {
        guard let conversationID else { return "" }
        return slots[conversationID]?.displayedText ?? ""
    }

    func statusText(for conversationID: String?) -> String? {
        guard let conversationID else { return nil }
        return slots[conversationID]?.statusText
    }

    func activities(for conversationID: String?) -> [AdeckDaemonToolActivity] {
        guard let conversationID else { return [] }
        return slots[conversationID]?.activities ?? []
    }

    func usage(for conversationID: String?) -> AdeckDaemonTokenUsage? {
        guard let conversationID else { return nil }
        return slots[conversationID]?.usage
    }

    func renderRevision(for conversationID: String?) -> UInt64 {
        guard let conversationID else { return 0 }
        return slots[conversationID]?.renderRevision ?? 0
    }

    func hasVisibleContent(for conversationID: String?) -> Bool {
        guard let conversationID, let slot = slots[conversationID] else { return false }
        return !slot.displayedText.isEmpty || !slot.activities.isEmpty || (slot.isStreaming && slot.statusText != nil)
    }

    func begin(conversationID: String, runID: String) {
        var slot = StreamSlot(conversationID: conversationID, runID: runID)
        slot.isStreaming = true
        slot.renderRevision = (slots[conversationID]?.renderRevision ?? 0) &+ 1
        slots[conversationID] = slot
        primaryConversationID = conversationID
        syncPublishedLegacyMirror()
    }

    func appendDelta(_ delta: String, conversationID: String, runID: String) {
        guard !delta.isEmpty else { return }
        if slots[conversationID]?.runID != runID {
            begin(conversationID: conversationID, runID: runID)
        }
        guard var slot = slots[conversationID] else { return }
        let wasEmpty = slot.displayedText.isEmpty && slot.targetText.isEmpty
        slot.targetText += delta
        slot.isStreaming = true
        slot.statusText = nil
        slots[conversationID] = slot
        primaryConversationID = conversationID
        if wasEmpty {
            // Emit the first slice synchronously for instant time-to-first-token.
            stepReveal()
        } else {
            syncPublishedLegacyMirror()
        }
        scheduleRevealTimerIfNeeded()
    }

    func setStatus(_ status: String?, conversationID: String, runID: String) {
        guard var slot = slots[conversationID], slot.runID == runID else { return }
        if slot.statusText != status {
            slot.statusText = status
            slot.renderRevision &+= 1
            slots[conversationID] = slot
            syncPublishedLegacyMirror()
        }
    }

    func upsertActivity(_ activity: AdeckDaemonToolActivity, conversationID: String, runID: String) {
        if slots[conversationID]?.runID != runID {
            begin(conversationID: conversationID, runID: runID)
        }
        guard var slot = slots[conversationID] else { return }
        var changed = false
        if let idx = slot.activities.firstIndex(where: { $0.id == activity.id }) {
            if slot.activities[idx] != activity {
                slot.activities[idx] = activity
                changed = true
            }
        } else if slot.activities.count < Self.maxLiveActivities {
            slot.activities.append(activity)
            changed = true
        }
        if changed {
            slot.renderRevision &+= 1
            slots[conversationID] = slot
            syncPublishedLegacyMirror()
        }
    }

    func setUsage(_ nextUsage: AdeckDaemonTokenUsage, conversationID: String, runID: String) {
        if slots[conversationID]?.runID != runID {
            begin(conversationID: conversationID, runID: runID)
        }
        guard var slot = slots[conversationID] else { return }
        if slot.usage != nextUsage {
            slot.usage = nextUsage
            slot.renderRevision &+= 1
            slots[conversationID] = slot
            syncPublishedLegacyMirror()
        }
    }

    func reset(conversationID: String, runID: String) {
        guard var slot = slots[conversationID], slot.runID == runID else { return }
        slot.targetText = ""
        slot.revealedUTF8Offset = 0
        slot.displayedText = ""
        slot.activities = []
        slot.usage = nil
        slot.renderRevision &+= 1
        slots[conversationID] = slot
        syncPublishedLegacyMirror()
        scheduleRevealTimerIfNeeded()
    }

    /// Flushes any unrevealed tail immediately when a turn completes while keeping
    /// the bubble visible until the persisted SQLite snapshot swaps in atomically.
    func finalizeOutput(_ finalText: String, conversationID: String, runID: String) {
        var slot = slots[conversationID] ?? StreamSlot(conversationID: conversationID, runID: runID)
        slot.runID = runID
        slot.targetText = finalText
        slot.revealedUTF8Offset = finalText.utf8.count
        slot.displayedText = finalText
        slot.statusText = nil
        for idx in slot.activities.indices where slot.activities[idx].status == "running" {
            slot.activities[idx].status = "completed"
        }
        slot.isStreaming = false
        slot.renderRevision &+= 1
        slots[conversationID] = slot
        syncPublishedLegacyMirror()
        scheduleRevealTimerIfNeeded()
    }

    func clear(conversationID: String? = nil, runID: String? = nil) {
        if let conversationID {
            guard let existing = slots[conversationID] else { return }
            if let runID, existing.runID != runID { return }
            slots.removeValue(forKey: conversationID)
            if primaryConversationID == conversationID {
                primaryConversationID = slots.values.first(where: \.isStreaming)?.conversationID ?? slots.keys.first
            }
        } else {
            slots.removeAll()
            primaryConversationID = nil
        }
        syncPublishedLegacyMirror()
        scheduleRevealTimerIfNeeded()
    }

    /// Clears any external-origin (`external-*`) streaming slots left behind when
    /// the daemon SSE stream disconnects, returning the affected conversation IDs.
    @discardableResult
    func clearExternalStreams() -> [String] {
        let externalIDs = slots.values
            .filter { $0.runID.hasPrefix("external-") }
            .map(\.conversationID)
        guard !externalIDs.isEmpty else { return [] }
        for id in externalIDs {
            slots.removeValue(forKey: id)
            if primaryConversationID == id {
                primaryConversationID = slots.values.first(where: \.isStreaming)?.conversationID ?? slots.keys.first
            }
        }
        syncPublishedLegacyMirror()
        scheduleRevealTimerIfNeeded()
        return externalIDs
    }

    private func syncPublishedLegacyMirror() {
        let focusID = primaryConversationID.flatMap { slots[$0] != nil ? $0 : nil }
            ?? slots.values.first(where: \.isStreaming)?.conversationID
            ?? slots.keys.first
        primaryConversationID = focusID
        if let focusID, let slot = slots[focusID] {
            activeConversationID = slot.conversationID
            activeRunID = slot.runID
            displayedText = slot.displayedText
            statusText = slot.statusText
            activities = slot.activities
            usage = slot.usage
        } else {
            activeConversationID = nil
            activeRunID = nil
            displayedText = ""
            statusText = nil
            activities = []
            usage = nil
        }
        let nextActiveIDs = activeStreamingConversationIDs
        if activeStreamingIDs != nextActiveIDs {
            activeStreamingIDs = nextActiveIDs
        }
        isStreaming = !nextActiveIDs.isEmpty
        renderRevision &+= 1
    }

    private func scheduleRevealTimerIfNeeded() {
        var minIntervalMs: Int?
        for slot in slots.values {
            let total = slot.targetText.utf8.count
            let remaining = total - slot.revealedUTF8Offset
            guard remaining > 0 else { continue }
            let cadence = Self.revealCadence(remainingUTF8Bytes: remaining, totalUTF8Bytes: total)
            if let current = minIntervalMs {
                minIntervalMs = min(current, cadence.intervalMs)
            } else {
                minIntervalMs = cadence.intervalMs
            }
        }
        guard let desiredIntervalMs = minIntervalMs else {
            stopTimer()
            return
        }
        if revealTimer != nil, activeIntervalMs == desiredIntervalMs {
            return
        }
        stopTimer()
        activeIntervalMs = desiredIntervalMs
        let timer = DispatchSource.makeTimerSource(queue: .main)
        let interval = DispatchTimeInterval.milliseconds(desiredIntervalMs)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.stepReveal()
            }
        }
        revealTimer = timer
        timer.resume()
    }

    private func stepReveal() {
        var anyAdvanced = false
        var anyRemaining = false
        for id in Array(slots.keys) {
            guard var slot = slots[id] else { continue }
            let total = slot.targetText.utf8.count
            let remaining = total - slot.revealedUTF8Offset
            guard remaining > 0 else { continue }

            let cadence = Self.revealCadence(remainingUTF8Bytes: remaining, totalUTF8Bytes: total)
            let nextOffset = Self.advanceUTF8Offset(
                in: slot.targetText,
                from: slot.revealedUTF8Offset,
                byGraphemes: cadence.graphemesPerFrame
            )
            slot.revealedUTF8Offset = nextOffset
            if nextOffset >= total {
                slot.displayedText = slot.targetText
            } else {
                let endUTF8 = slot.targetText.utf8.index(slot.targetText.utf8.startIndex, offsetBy: nextOffset)
                let endIndex = endUTF8.samePosition(in: slot.targetText) ?? slot.targetText.endIndex
                slot.displayedText = String(slot.targetText[..<endIndex])
                anyRemaining = true
            }
            slot.renderRevision &+= 1
            slots[id] = slot
            anyAdvanced = true
        }
        if anyAdvanced {
            syncPublishedLegacyMirror()
        }
        if !anyRemaining {
            stopTimer()
        } else {
            scheduleRevealTimerIfNeeded()
        }
    }

    private func stopTimer() {
        revealTimer?.setEventHandler {}
        revealTimer?.cancel()
        revealTimer = nil
    }
}

/// Explicit outcome recorded for a live AdeckDaemon turn observed during this
/// app session. Only genuine completions (`completed`) advance `turnEndedAt` and
/// trigger Agent Finished notifications; stopped, canceled, or failed turns
/// (`interrupted`) never fire completion popups.
enum AdeckDaemonTurnOutcome: Equatable, Sendable {
    case completed(at: Date)
    case interrupted(at: Date)

    var recordedAt: Date {
        switch self {
        case .completed(let date), .interrupted(let date):
            return date
        }
    }

    var completedAt: Date? {
        if case .completed(let date) = self {
            return date
        }
        return nil
    }

    var isInterrupted: Bool {
        if case .interrupted = self {
            return true
        }
        return false
    }
}

/// Pure notification and preview policy for projecting AdeckDaemon daemon events
/// and conversation turns into `AdeckHUD`.
enum AdeckDaemonHUDNotificationPolicy {
    enum TerminalTurnEventKind: Equatable, Sendable {
        case completed
        case interrupted
    }

    struct TurnPreview: Equatable, Sendable {
        let lastUserPrompt: String?
        let lastUserPromptAt: Date?
        let lastAssistantMessage: String?

        init(
            lastUserPrompt: String?,
            lastUserPromptAt: Date? = nil,
            lastAssistantMessage: String?
        ) {
            self.lastUserPrompt = lastUserPrompt
            self.lastUserPromptAt = lastUserPromptAt
            self.lastAssistantMessage = lastAssistantMessage
        }
    }

    /// Classifies daemon turn lifecycle events into genuine completions versus
    /// interruptions (stopped, canceled, failed).
    static func terminalTurnKind(for eventType: String) -> TerminalTurnEventKind? {
        let lowered = eventType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lowered.contains("turn") else { return nil }
        if lowered.contains("stopped")
            || lowered.contains("cancel")
            || lowered.contains("error")
            || lowered.contains("fail") {
            return .interrupted
        }
        if lowered.contains("completed") || lowered.contains("finished") {
            return .completed
        }
        return nil
    }

    /// Parses the daemon `EventRecord.created_at` RFC3339 timestamp from raw SSE JSON.
    static func parseEventTimestamp(from rawJSON: String) -> Date? {
        guard let data = rawJSON.data(using: .utf8),
              let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawDate = envelope["created_at"] as? String else {
            return nil
        }
        return AdeckDaemonConversationTurnBuilder.parseDate(rawDate)
    }

    /// Returns true when an SSE event was recorded before the current stream
    /// connected (e.g. historical SQLite backlog replayed by an older daemon),
    /// so it must never start live streaming slots or pop up Agent Finished.
    static func isHistoricalBacklogEvent(
        rawJSON: String,
        streamConnectedAt: Date,
        graceWindow: TimeInterval = 3.0
    ) -> Bool {
        guard let eventDate = parseEventTimestamp(from: rawJSON) else {
            return false
        }
        return eventDate < streamConnectedAt.addingTimeInterval(-graceWindow)
    }

    /// Pairs the latest user prompt with the assistant reply belonging to that
    /// same turn. Never pairs a newer unanswered user prompt (e.g. a stopped,
    /// failed, or in-flight turn) with an assistant reply from an earlier turn,
    /// and never substitutes a workspace path as the assistant reply.
    static func resolveTurnPreview(
        messages: [AdeckDaemonMessage],
        streamedReply: String?,
        isRunning: Bool
    ) -> TurnPreview {
        let lastUserIndex = messages.lastIndex {
            $0.role == .user && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let lastAssistantIndex = messages.lastIndex {
            $0.role == .assistant && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let lastUserPrompt = lastUserIndex.map {
            messages[$0].content.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lastUserPromptAt = lastUserIndex.flatMap {
            AdeckDaemonConversationTurnBuilder.parseDate(messages[$0].createdAt)
        }
        let trimmedStreamed = streamedReply?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedStreamed, !trimmedStreamed.isEmpty {
            return TurnPreview(
                lastUserPrompt: lastUserPrompt,
                lastUserPromptAt: lastUserPromptAt,
                lastAssistantMessage: trimmedStreamed
            )
        }
        if isRunning {
            return TurnPreview(
                lastUserPrompt: lastUserPrompt,
                lastUserPromptAt: lastUserPromptAt,
                lastAssistantMessage: nil
            )
        }
        if let lastAssistantIndex {
            if let lastUserIndex, lastAssistantIndex < lastUserIndex {
                return TurnPreview(
                    lastUserPrompt: lastUserPrompt,
                    lastUserPromptAt: lastUserPromptAt,
                    lastAssistantMessage: nil
                )
            }
            let reply = messages[lastAssistantIndex].content.trimmingCharacters(in: .whitespacesAndNewlines)
            return TurnPreview(
                lastUserPrompt: lastUserPrompt,
                lastUserPromptAt: lastUserPromptAt,
                lastAssistantMessage: reply
            )
        }
        return TurnPreview(
            lastUserPrompt: lastUserPrompt,
            lastUserPromptAt: lastUserPromptAt,
            lastAssistantMessage: nil
        )
    }
}

/// Pure event-routing predicate determining whether an incoming `adeck-daemon`
/// SSE event should trigger a lightweight session-roster refresh so newly
/// created Cron, Channel, Dispatch, or CLI sessions appear in the sidebar
/// immediately without waiting for the turn to finish.
enum AdeckDaemonSessionSyncPolicy {
    static func shouldRefreshSessionsList(
        eventType: String,
        sessionID: String?,
        knownSessionIDs: Set<String>
    ) -> Bool {
        let normalized = eventType.lowercased()
        if normalized == "cron.fired" || normalized == "cron.finished" {
            return true
        }
        if normalized == "turn.started" {
            return true
        }
        if normalized == "turn.delta"
            || normalized == "turn.status"
            || normalized == "turn.activity"
            || normalized == "turn.usage"
            || normalized.contains("dispatch") {
            if let sessionID, !sessionID.isEmpty, !knownSessionIDs.contains(sessionID) {
                return true
            }
        }
        return false
    }
}

/// Central state store for Adeck's native AdeckDaemon window and AgenticLauncher
/// quick-chat, backed exclusively by the standalone headless Rust `adeck-daemon` daemon.
@MainActor
final class AdeckDaemonStore: ObservableObject {
    static let shared = AdeckDaemonStore()

    /// Isolated high-frequency streaming state observed directly by live streaming
    /// bubble views without invalidating the rest of the chat tree.
    let streamingBuffer = AdeckDaemonStreamingBuffer()

    @Published private(set) var bots: [VaultAgentProfile] = VaultAgentProfile.builtInDefaults
    @Published var selectedBotID: String = "assistant"
    @Published private(set) var sessions: [AdeckDaemonConversationSummary] = []
    @Published private(set) var selectedConversationID: String?
    @Published private(set) var snapshot: AdeckDaemonConversationSnapshot?
    @Published private(set) var loading = false
    @Published private(set) var isSubmitting = false
    @Published private(set) var errorCode: String?
    @Published private(set) var errorMessage: String?
    @Published var draft: String = ""

    @Published private(set) var cronJobs: [AdeckDaemonClient.DaemonCronJob] = []
    @Published private(set) var cronRunsByJobID: [String: [AdeckDaemonClient.DaemonCronRun]] = [:]
    @Published private(set) var dispatches: [AdeckDaemonClient.DaemonDispatch] = []
    @Published private(set) var inspectedDispatch: AdeckDaemonClient.DaemonDispatch?
    @Published private(set) var daemonChannels: [AdeckDaemonChannel] = []
    @Published private(set) var targets: [AdeckDaemonTarget] = []
    @Published private(set) var openAttentions: [AdeckDaemonClient.DaemonAttention] = []
    @Published private(set) var interruptedTurns: [AdeckDaemonInterruptedTurn] = []
    @Published private(set) var liveStreamStatus: String?
    @Published private(set) var actionBanner: String?
    /// Underlying local CLI transcript metadata resolved off-main for Bot sessions
    /// backed by a local CLI executor (Claude, Codex, Cursor, Antigravity, etc.).
    @Published private(set) var underlyingCLITranscriptURLByConversationID: [String: URL] = [:]
    @Published private(set) var underlyingCLIUsageByConversationID: [String: AgentTokenUsage] = [:]

    struct PendingOptimisticMessage: Equatable, Sendable {
        let message: AdeckDaemonMessage
        let baselineUserMessageCount: Int
    }

    private let client = AdeckDaemonClient.shared
    private var snapshotCache: [String: AdeckDaemonConversationSnapshot] = [:]
    private var pendingOptimisticMessagesByConversationID: [String: [PendingOptimisticMessage]] = [:]
    private var inFlightSubmissionCount = 0
    private var underlyingCLILookupStampByConversationID: [String: String] = [:]
    private var underlyingCLILookupTasks: [String: Task<Void, Never>] = [:]
    private var launcherWorkspacesByConversationID: [String: String] = [:]
    private var launcherTrackedConversationIDs: Set<String> = []
    private var pendingLauncherRedirects: [String: String] = [:]
    private var pendingLauncherRedirectOrder: [String] = []
    private var cancelledPendingLauncherIDs: Set<String> = []
    private var refreshTask: Task<Void, Never>?
    private var sessionsListRefreshTask: Task<Void, Never>?
    private var eventStreamTask: Task<Void, Never>?
    private var eventStreamConsumerTokens: Set<String> = []
    private var eventStreamConnectedAt: Date = Date()
    private var lastEventSeq: Int64 = 0
    private var bannerClearTask: Task<Void, Never>?
    private var hudSyncCancellables: Set<AnyCancellable> = []
    private var hudSyncPendingTask: Task<Void, Never>?
    private var turnOutcomeByConversationID: [String: AdeckDaemonTurnOutcome] = [:]

    private init() {
        setupHUDStatusSync()
    }

    private func setupHUDStatusSync() {
        $sessions
            .sink { [weak self] _ in self?.scheduleHUDStatusSync() }
            .store(in: &hudSyncCancellables)
        $openAttentions
            .sink { [weak self] _ in self?.scheduleHUDStatusSync() }
            .store(in: &hudSyncCancellables)
        $dispatches
            .sink { [weak self] _ in self?.scheduleHUDStatusSync() }
            .store(in: &hudSyncCancellables)
        $bots
            .sink { [weak self] _ in self?.scheduleHUDStatusSync() }
            .store(in: &hudSyncCancellables)
        $snapshot
            .sink { [weak self] _ in self?.scheduleHUDStatusSync() }
            .store(in: &hudSyncCancellables)
        streamingBuffer.$activeStreamingIDs
            .removeDuplicates()
            .sink { [weak self] _ in
                // Active stream membership flips only on turn start/stop (never
                // per-token), so forwarding objectWillChange keeps sidebar badges
                // and Bot running counters reactive without 60fps re-diffs.
                self?.objectWillChange.send()
                self?.scheduleHUDStatusSync()
            }
            .store(in: &hudSyncCancellables)
        streamingBuffer.$statusText
            .removeDuplicates()
            .sink { [weak self] _ in self?.scheduleHUDStatusSync() }
            .store(in: &hudSyncCancellables)
    }

    private func scheduleHUDStatusSync() {
        guard hudSyncPendingTask == nil else { return }
        hudSyncPendingTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self, !Task.isCancelled else { return }
            self.hudSyncPendingTask = nil
            self.syncBotSessionsToHUD()
        }
    }

    /// Projects active, waiting-attention, and recently finished AdeckDaemon Bot
    /// sessions into `AdeckHUDManager.shared` so the menu-bar Status Bar icon,
    /// Agent Status panel, and completion/attention notifications stay in sync.
    func syncBotSessionsToHUD() {
        let now = Date()
        let runningIDs = allRunningConversationIDs
        let activeDispatchSessionIDs = Set(dispatches.filter(\.isActiveState).map(\.sessionID))
        let effectiveRunningIDs = runningIDs.union(activeDispatchSessionIDs)

        // Clear any stale previous turn outcome once a session starts running again.
        for runningID in effectiveRunningIDs {
            turnOutcomeByConversationID.removeValue(forKey: runningID)
        }

        // Prune turn outcomes older than 30 minutes to keep the panel bounded.
        let retentionWindow: TimeInterval = 30 * 60
        turnOutcomeByConversationID = turnOutcomeByConversationID.filter { _, outcome in
            now.timeIntervalSince(outcome.recordedAt) <= retentionWindow
        }

        var attentionBySessionID: [String: AdeckDaemonClient.DaemonAttention] = [:]
        for att in openAttentions {
            if let sid = att.sessionID, !sid.isEmpty, attentionBySessionID[sid] == nil {
                attentionBySessionID[sid] = att
            }
        }

        let summaryByID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        var candidateIDs = Set<String>()
        candidateIDs.formUnion(effectiveRunningIDs)
        candidateIDs.formUnion(attentionBySessionID.keys)
        candidateIDs.formUnion(turnOutcomeByConversationID.keys)

        // Include recent sessions updated within the retention window (up to 6)
        // so opening the Status Bar panel shows live Bot status even while idle.
        for summary in sessions.prefix(6) {
            if let updated = AdeckDaemonConversationTurnBuilder.parseDate(summary.updatedAt ?? summary.createdAt),
               now.timeIntervalSince(updated) <= retentionWindow {
                candidateIDs.insert(summary.id)
            }
        }

        var inputs: [AdeckHUDManager.BotSessionStatusInput] = []
        inputs.reserveCapacity(candidateIDs.count)

        for convID in candidateIDs where !Self.isPendingLauncherConversationID(convID) {
            let summary = summaryByID[convID]
            let snap = cachedSnapshot(for: convID)
            let botID = summary?.effectiveBotID ?? snap?.effectiveBotID ?? "assistant"
            let bot = resolvedBot(forID: botID)
            let title = summary?.resolvedTitle
                ?? snap?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? bot.title

            let attention = attentionBySessionID[convID]
            let isRunning = effectiveRunningIDs.contains(convID)
            let status: AgentStatus
            let statusText: String?
            if let attention {
                let kindLower = attention.kind.lowercased()
                status = (kindLower.contains("question") || kindLower.contains("input") || kindLower.contains("reply"))
                    ? .waitingQuestion
                    : .waitingApproval
                statusText = attention.title.isEmpty ? attention.detail : attention.title
            } else if isRunning {
                status = streamingBuffer.isStreaming(conversationID: convID) ? .running : .processing
                if let liveStatus = streamingBuffer.statusText(for: convID), !liveStatus.isEmpty {
                    statusText = liveStatus
                } else if let activeDisp = dispatches.first(where: { $0.sessionID == convID && $0.isActiveState }) {
                    statusText = AdeckDaemonRailWorkspaceStore.dispatchDisplayLabel(activeDisp)
                } else {
                    statusText = String(localized: "Thinking…")
                }
            } else {
                status = .idle
                statusText = nil
            }

            let preview = AdeckDaemonHUDNotificationPolicy.resolveTurnPreview(
                messages: snap?.messages ?? [],
                streamedReply: streamingBuffer.displayedText(for: convID),
                isRunning: isRunning
            )
            let parsedUpdated = AdeckDaemonConversationTurnBuilder.parseDate(
                snap?.updatedAt ?? summary?.updatedAt ?? summary?.createdAt
            )
            let outcome = isRunning ? nil : turnOutcomeByConversationID[convID]
            // Only genuine live completions observed in this session stamp
            // `turnEndedAt`. Historical idle sessions, metadata edits/renames,
            // and stopped/errored turns leave `turnEndedAt == nil` so they never
            // fire false Agent Finished popups.
            let turnEndedAt = status == .idle ? outcome?.completedAt : nil
            let lastActivity = isRunning
                ? now
                : (outcome?.recordedAt ?? parsedUpdated ?? now)

            inputs.append(AdeckHUDManager.BotSessionStatusInput(
                conversationID: convID,
                botID: bot.id,
                botName: bot.title,
                sessionTitle: title,
                workspacePath: summary?.effectiveWorkspacePath ?? launcherWorkspacesByConversationID[convID],
                model: bot.defaultModel ?? summary?.executorID,
                status: status,
                statusText: statusText,
                lastUserPrompt: preview.lastUserPrompt,
                lastUserPromptAt: preview.lastUserPromptAt,
                lastAssistantMessage: preview.lastAssistantMessage,
                turnEndedAt: turnEndedAt,
                lastActivity: lastActivity,
                interrupted: outcome?.isInterrupted ?? false
            ))
        }

        AdeckHUDManager.shared.syncBotSessions(inputs)
    }

    var isRunning: Bool {
        guard let convID = selectedConversationID ?? snapshot?.id else {
            return false
        }
        return isConversationActivelyRunning(convID)
    }

    var canSubmit: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSubmitting && !isRunning
    }

    // MARK: - Multi-Bot Roster & Channel Binding

    var sortedBots: [VaultAgentProfile] {
        let source = bots.isEmpty ? VaultAgentProfile.builtInDefaults : bots
        let builtInOrder: [String: Int] = ["assistant": 0, "coder": 1, "devops": 2]
        return source.sorted { lhs, rhs in
            let lRank = builtInOrder[lhs.id] ?? 100
            let rRank = builtInOrder[rhs.id] ?? 100
            if lRank != rRank { return lRank < rRank }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    func bot(forID id: String?) -> VaultAgentProfile? {
        guard let raw = id?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return bots.first(where: { $0.id == "assistant" }) ?? VaultAgentProfile.builtInDefaults.first
        }
        return bots.first(where: { $0.id == raw || $0.name == raw })
            ?? VaultAgentProfile.builtInDefaults.first(where: { $0.id == raw || $0.name == raw })
    }

    func resolvedBot(forID id: String?) -> VaultAgentProfile {
        if let found = bot(forID: id) {
            return found
        }
        let cleaned = (id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty {
            return VaultAgentProfile(id: cleaned, name: cleaned, title: cleaned)
        }
        return bots.first ?? VaultAgentProfile.builtInDefaults[0]
    }

    func bot(forSession session: AdeckDaemonConversationSummary) -> VaultAgentProfile {
        resolvedBot(forID: session.effectiveBotID)
    }

    func sessions(forBotID botID: String) -> [AdeckDaemonConversationSummary] {
        sessions.filter { $0.effectiveBotID == botID }
    }

    /// Channels bound to the given Bot. Legacy channels created without an
    /// explicit `agent_id` default to the built-in `"assistant"` Bot so they
    /// remain visible and manageable without manual migration.
    func channels(forBotID botID: String) -> [AdeckDaemonChannel] {
        daemonChannels.filter { ch in
            let owner = (ch.agentID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if owner.isEmpty {
                return botID == "assistant"
            }
            return owner == botID
        }
    }

    var allRunningConversationIDs: Set<String> {
        var ids = streamingBuffer.activeStreamingConversationIDs
        ids.formUnion(AdeckDaemonRuntime.shared.activeConversationIDsSync)
        for session in sessions where session.isLiveRunning {
            ids.insert(session.id)
        }
        if let snap = snapshot, snap.activeRun?.state.isActive == true {
            ids.insert(snap.id)
        }
        return ids
    }

    func activeSessionCount(forBotID botID: String) -> Int {
        let running = allRunningConversationIDs
        return sessions.filter { $0.effectiveBotID == botID && running.contains($0.id) }.count
    }

    func openAttentions(forBotID botID: String) -> [AdeckDaemonClient.DaemonAttention] {
        let botSessionIDs = Set(sessions.filter { $0.effectiveBotID == botID }.map(\.id))
        return openAttentions.filter { att in
            guard let sid = att.sessionID else { return false }
            return botSessionIDs.contains(sid)
        }
    }

    func refreshBots() {
        Task {
            await refreshBotsAsync()
        }
    }

    @discardableResult
    func refreshBotsAsync() async -> [VaultAgentProfile] {
        guard await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 3.0) else {
            return bots
        }
        if let fetched = try? await client.fetchAgents(), !fetched.isEmpty {
            bots = fetched
            return fetched
        }
        return bots
    }

    @discardableResult
    func saveBot(_ profile: VaultAgentProfile) async throws -> VaultAgentProfile {
        let ready = await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 5.0)
        guard ready else {
            throw RemoteAPIError(code: "adeck_daemon_unavailable", status: 503)
        }
        let saved = try await client.upsertAgent(profile)
        await refreshBotsAsync()
        if !openAttentions.isEmpty {
            refreshAttentions()
        }
        selectedBotID = saved.id
        flashBanner(String(localized: "Bot saved."))
        return saved
    }

    @discardableResult
    func deleteBot(id: String) async throws -> Bool {
        let ready = await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 5.0)
        guard ready else {
            throw RemoteAPIError(code: "adeck_daemon_unavailable", status: 503)
        }
        let deleted = try await client.deleteAgent(id: id)
        if deleted {
            if selectedBotID == id {
                selectedBotID = "assistant"
            }
            await refreshBotsAsync()
            await refreshDaemonChannelsAsync()
            flashBanner(String(localized: "Bot deleted."))
        }
        return deleted
    }

    @discardableResult
    func assignChannel(id: String, toBotID botID: String?) async throws -> AdeckDaemonChannel {
        let ready = await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 5.0)
        guard ready else {
            throw RemoteAPIError(code: "adeck_daemon_unavailable", status: 503)
        }
        let updated = try await client.updateChannel(id: id, agentID: botID ?? "")
        await refreshDaemonChannelsAsync()
        flashBanner(String(localized: "Channel binding updated."))
        return updated
    }

    @discardableResult
    func toggleChannelEnabled(id: String, enabled: Bool) async throws -> AdeckDaemonChannel {
        let ready = await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 5.0)
        guard ready else {
            throw RemoteAPIError(code: "adeck_daemon_unavailable", status: 503)
        }
        let updated = try await client.updateChannel(id: id, enabled: enabled)
        await refreshDaemonChannelsAsync()
        return updated
    }

    // MARK: - Workspace

    func ensureWorkingDirectory() {
        let dir = AdeckDaemonSettings.shared.effectiveWorkingDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    nonisolated static let pendingLauncherConversationPrefix = "pending-launcher-"

    nonisolated static func isPendingLauncherConversationID(_ conversationID: String) -> Bool {
        conversationID.hasPrefix(pendingLauncherConversationPrefix)
    }

    func resolvedConversationID(for conversationID: String) -> String {
        pendingLauncherRedirects[conversationID] ?? conversationID
    }

    private func recordPendingLauncherRedirect(from pendingID: String, to resolvedID: String) {
        pendingLauncherRedirects[pendingID] = resolvedID
        pendingLauncherRedirectOrder.append(pendingID)
        if pendingLauncherRedirectOrder.count > 32 {
            let evicted = pendingLauncherRedirectOrder.removeFirst()
            pendingLauncherRedirects.removeValue(forKey: evicted)
        }
    }

    nonisolated static func makePendingLauncherSnapshot(
        pendingID: String,
        title: String,
        prompt: String,
        operationID: String,
        agentID: String,
        nowISO: String = ISO8601DateFormatter().string(from: Date())
    ) -> (snapshot: AdeckDaemonConversationSnapshot, userMessage: AdeckDaemonMessage, activeRun: AdeckDaemonRun) {
        let pendingRunID = "pending-run-\(operationID)"
        let userMessage = AdeckDaemonMessage(
            id: "optimistic-\(operationID)",
            runID: pendingRunID,
            ordinal: 1,
            role: .user,
            content: prompt,
            status: .pending,
            revision: 1,
            clientOperationID: operationID,
            createdAt: nowISO,
            updatedAt: nowISO
        )
        let activeRun = AdeckDaemonRun(
            id: pendingRunID,
            userMessageID: userMessage.id,
            assistantMessageID: "pending-assistant-\(operationID)",
            state: .running,
            submissionOperationID: operationID,
            dispatchGeneration: 1,
            errorCode: nil,
            createdAt: nowISO,
            updatedAt: nowISO,
            startedAt: nowISO,
            finishedAt: nil
        )
        let snapshot = AdeckDaemonConversationSnapshot(
            id: pendingID,
            deviceID: "local",
            title: title,
            version: 0,
            latestEventSequence: 0,
            messages: [userMessage],
            activeRun: activeRun,
            actions: [],
            plan: nil,
            adeckDaemonProjectID: nil,
            host: AdeckDaemonHostStatus(online: true, supported: true),
            pinned: false,
            pinnedAt: nil,
            createdAt: nowISO,
            updatedAt: nowISO,
            agentID: agentID
        )
        return (snapshot, userMessage, activeRun)
    }

    func launcherWorkspace(for conversationID: String) -> String? {
        launcherWorkspacesByConversationID[resolvedConversationID(for: conversationID)]
    }

    func isLauncherNotchTaskTracked(_ conversationID: String) -> Bool {
        let resolvedID = resolvedConversationID(for: conversationID)
        guard !Self.isPendingLauncherConversationID(resolvedID) else { return false }
        return launcherTrackedConversationIDs.contains(resolvedID)
    }

    func isConfigurationConfirmed(planID: String) -> Bool {
        true
    }

    func cachedSnapshot(for conversationID: String) -> AdeckDaemonConversationSnapshot? {
        let resolvedID = resolvedConversationID(for: conversationID)
        if snapshot?.id == resolvedID { return snapshot }
        return snapshotCache[resolvedID]
    }

    /// Evicts non-active, non-visible Bot conversation snapshots from the
    /// in-memory cache under memory pressure. Evicted conversations reload
    /// transparently from the local loopback daemon on next selection.
    @discardableResult
    func trimNonActiveSnapshotCache(extraProtectedIDs: Set<String> = []) -> Int {
        var protectedIDs = Set(AdeckDaemonRailWorkspaceStore.shared.presentedConversationByScope.values)
        protectedIDs.formUnion(extraProtectedIDs)
        if let selectedConversationID, !selectedConversationID.isEmpty {
            protectedIDs.insert(selectedConversationID)
        }
        if let currentID = snapshot?.id, !currentID.isEmpty {
            protectedIDs.insert(currentID)
        }
        let before = snapshotCache.count
        snapshotCache = Self.filteringSnapshotCacheForMemoryRelief(
            snapshotCache,
            protectedIDs: protectedIDs
        )
        return before - snapshotCache.count
    }

    nonisolated static func filteringSnapshotCacheForMemoryRelief(
        _ cache: [String: AdeckDaemonConversationSnapshot],
        protectedIDs: Set<String>
    ) -> [String: AdeckDaemonConversationSnapshot] {
        cache.filter { id, snap in
            if protectedIDs.contains(id) { return true }
            if let active = snap.activeRun, active.state.isActive {
                return true
            }
            return false
        }
    }

    func dispatches(forConversationID conversationID: String) -> [AdeckDaemonClient.DaemonDispatch] {
        dispatches.filter { $0.sessionID == conversationID }
    }

    func attachableDispatches(forConversationID conversationID: String) -> [AdeckDaemonClient.DaemonDispatch] {
        dispatches.filter { $0.sessionID == conversationID && $0.hasAttachableTmux }
    }

    func openAttentions(forConversationID conversationID: String) -> [AdeckDaemonClient.DaemonAttention] {
        openAttentions.filter { $0.sessionID == conversationID }
    }

    func isConversationActivelyRunning(_ conversationID: String) -> Bool {
        if streamingBuffer.isStreaming(conversationID: conversationID) {
            return true
        }
        if AdeckDaemonRuntime.shared.isRunningSync(conversationID: conversationID) {
            return true
        }
        if dispatches.contains(where: { $0.sessionID == conversationID && $0.isActiveState }) {
            return true
        }
        if let summary = sessions.first(where: { $0.id == conversationID }),
           summary.activeRunState?.isActive == true {
            return true
        }
        if snapshot?.id == conversationID, snapshot?.activeRun?.state.isActive == true {
            return true
        }
        return false
    }

    func latestAssistantReply(forConversationID conversationID: String) -> String? {
        let streamed = streamingBuffer.displayedText(for: conversationID)
        if !streamed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return streamed
        }
        guard let snap = cachedSnapshot(for: conversationID) else { return nil }
        return snap.messages.last(where: { $0.role == .assistant && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?.content
    }

    func fullConversationText(forConversationID conversationID: String) -> String? {
        guard let snap = cachedSnapshot(for: conversationID), !snap.messages.isEmpty else {
            return nil
        }
        let converted: [ConversationMessage] = snap.messages.compactMap { msg in
            let trimmed = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            switch msg.role {
            case .user:
                return ConversationMessage(isUser: true, text: trimmed)
            case .assistant:
                return ConversationMessage(isUser: false, text: trimmed)
            case .system:
                return nil
            }
        }
        guard !converted.isEmpty else { return nil }
        return AgentSessionClipboard.fullText(converted)
    }

    /// Canonical local workspace URL for a Bot conversation, shared by the
    /// Bot header, underlying CLI metadata resolver, and the Right Sidebar
    /// File Tree / Git Changes panels.
    func resolvedWorkspaceURL(forConversationID conversationID: String) -> URL {
        let summary = sessions.first(where: { $0.id == conversationID })
        let snap = cachedSnapshot(for: conversationID)
        let bot = resolvedBot(forID: summary?.effectiveBotID ?? snap?.effectiveBotID ?? selectedBotID)
        let candidates: [String?] = [
            summary?.effectiveWorkspacePath,
            launcherWorkspace(for: conversationID),
            bot.defaultWorkspace,
            AdeckDaemonSettings.shared.effectiveWorkingDirectoryURL.path,
        ]
        for raw in candidates {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { continue }
            let expanded = (trimmed as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        }
        return AdeckDaemonSettings.shared.effectiveWorkingDirectoryURL.standardizedFileURL
    }

    func underlyingCLITranscriptURL(forConversationID conversationID: String) -> URL? {
        if let path = cachedSnapshot(for: conversationID)?.transcriptPath,
           !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: path)
        }
        return underlyingCLITranscriptURLByConversationID[conversationID]
    }

    /// Resolves the underlying local CLI transcript file and single-source token
    /// usage off the main actor when a Bot session is backed by a local CLI
    /// session (`coordinatorCLISessionID`). Safe to call repeatedly; deduplicated
    /// per `(cliSessionID, executor, messageCount)`.
    func refreshUnderlyingCLIMetadataIfNeeded(forConversationID conversationID: String) {
        let summary = sessions.first(where: { $0.id == conversationID })
        let snap = cachedSnapshot(for: conversationID)
        let cliSessionID = summary?.coordinatorCLISessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let knownTranscriptPath = snap?.transcriptPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (cliSessionID?.isEmpty == false) || (knownTranscriptPath?.isEmpty == false) else { return }

        let bot = resolvedBot(forID: summary?.effectiveBotID ?? snap?.effectiveBotID ?? selectedBotID)
        let rawExecutor = snap?.transcriptAgentID
            ?? summary?.executorID
            ?? bot.defaultExecutor
            ?? AdeckDaemonSettings.shared.driverEngineID
        let canonicalExecutor = AgentTokenLedger.canonicalSourceID(rawExecutor)
        let workspacePath = summary?.effectiveWorkspacePath
            ?? launcherWorkspace(for: conversationID)
            ?? bot.defaultWorkspace
            ?? AdeckDaemonSettings.shared.effectiveWorkingDirectoryURL.path
        let msgCount = snap?.messages.count ?? summary?.messageCount ?? 0
        let updatedKey = snap?.updatedAt ?? summary?.updatedAt ?? ""
        let stamp = "\(canonicalExecutor)\u{0}\(cliSessionID ?? "")\u{0}\(knownTranscriptPath ?? "")\u{0}\(msgCount)\u{0}\(updatedKey)"

        if underlyingCLILookupStampByConversationID[conversationID] == stamp,
           underlyingCLILookupTasks[conversationID] == nil {
            return
        }
        underlyingCLILookupStampByConversationID[conversationID] = stamp
        underlyingCLILookupTasks[conversationID]?.cancel()
        underlyingCLILookupTasks[conversationID] = Task { [weak self] in
            let resolved = await Task.detached(priority: .utility) {
                Self.resolveUnderlyingCLIMetadataOffMain(
                    executorID: canonicalExecutor,
                    cliSessionID: cliSessionID ?? "",
                    workspacePath: workspacePath,
                    knownTranscriptPath: knownTranscriptPath
                )
            }.value
            guard !Task.isCancelled, let self else { return }
            self.underlyingCLILookupTasks[conversationID] = nil
            if let url = resolved.transcriptURL {
                if self.underlyingCLITranscriptURLByConversationID[conversationID] != url {
                    self.underlyingCLITranscriptURLByConversationID[conversationID] = url
                }
            } else {
                self.underlyingCLITranscriptURLByConversationID.removeValue(forKey: conversationID)
            }
            if let usage = resolved.usage {
                if self.underlyingCLIUsageByConversationID[conversationID] != usage {
                    self.underlyingCLIUsageByConversationID[conversationID] = usage
                }
            } else {
                self.underlyingCLIUsageByConversationID.removeValue(forKey: conversationID)
            }
        }
    }

    nonisolated static func resolveUnderlyingCLIMetadataOffMain(
        executorID: String,
        cliSessionID: String,
        workspacePath: String?,
        knownTranscriptPath: String? = nil
    ) -> (transcriptURL: URL?, usage: AgentTokenUsage?) {
        let transcriptURL: URL?
        if let knownTranscriptPath, !knownTranscriptPath.isEmpty {
            transcriptURL = URL(fileURLWithPath: knownTranscriptPath)
        } else if !cliSessionID.isEmpty {
            transcriptURL = locateUnderlyingCLITranscriptURL(
                executorID: executorID,
                cliSessionID: cliSessionID,
                workspacePath: workspacePath
            )
        } else {
            transcriptURL = nil
        }
        let usage: AgentTokenUsage?
        if executorID == "cursor" {
            let path = transcriptURL?.path(percentEncoded: false) ?? ""
            usage = AgentTokenUsageParser.parseCursor(
                transcriptPath: path,
                sessionID: cliSessionID
            )
        } else if let transcriptURL {
            usage = AgentTokenUsageParser.parse(
                path: transcriptURL.path(percentEncoded: false),
                sourceID: executorID
            )
        } else {
            usage = nil
        }
        return (transcriptURL, usage)
    }

    nonisolated static func locateUnderlyingCLITranscriptURL(
        executorID: String,
        cliSessionID: String,
        workspacePath: String?,
        adeckDaemonDataDirectory: String? = nil,
        homeDirectory: String = NSHomeDirectory()
    ) -> URL? {
        let dataDir = adeckDaemonDataDirectory
            ?? SocketPath.adeckDaemonDataDirectoryPath(homeDirectory: homeDirectory)
        guard let found = AdeckDaemonAgentClient.locateUnderlyingCLITranscriptSync(
            executorID: executorID,
            cliSessionID: cliSessionID,
            workspacePath: workspacePath,
            adeckDaemonDataDirectory: dataDir,
            homeDirectory: homeDirectory
        ) else {
            return nil
        }
        return URL(fileURLWithPath: found)
    }

    /// Aggregates canonical session-level `AgentTokenUsage` for a AdeckDaemon
    /// conversation from persisted message metadata plus any live in-flight turn
    /// usage, optionally enriched with single-step context occupancy from the
    /// underlying local CLI transcript/store (single source of truth).
    static func aggregateTokenUsage(
        messages: [AdeckDaemonMessage],
        liveUsage: AdeckDaemonTokenUsage?,
        underlyingCLIUsage: AgentTokenUsage? = nil
    ) -> AgentTokenUsage? {
        var agg = AgentTokenUsage(
            lastTurnMeasuresCache: true,
            allowsCumulativeContextFallback: false
        )
        var lastFoldedTurnInputTokens: UInt64 = 0

        func fold(_ item: AdeckDaemonTokenUsage) {
            guard item.hasData else { return }
            agg.inputTokens += item.inputTokens
            agg.outputTokens += item.outputTokens
            agg.cachedInputTokens += item.cachedInputTokens
            agg.cacheWriteTokens += item.cacheWriteTokens
            lastFoldedTurnInputTokens = item.inputTokens
            // Only accept explicit per-step `lastTurnInputTokens` — never copy
            // cumulative multi-step `item.inputTokens` into context occupancy.
            if item.lastTurnInputTokens > 0 {
                agg.lastTurnInputTokens = item.lastTurnInputTokens
                agg.lastTurnCachedInputTokens = item.lastTurnCachedInputTokens
                agg.lastTurnMeasuresCache = item.reportsCache
            } else {
                agg.lastTurnInputTokens = 0
                agg.lastTurnCachedInputTokens = 0
                agg.lastTurnMeasuresCache = false
            }
            if let cw = item.contextWindow, cw > 0 {
                agg.contextWindowLimit = cw
            }
            if let m = item.model, !m.isEmpty {
                agg.model = m
            }
            if item.reportsCache {
                agg.reportsCache = true
            }
            agg.callCount += 1
        }

        var lastPersistedUsage: AdeckDaemonTokenUsage?
        for msg in messages {
            if let u = msg.usage, u.hasData {
                fold(u)
                lastPersistedUsage = u
            }
        }
        if let liveUsage, liveUsage.hasData, liveUsage != lastPersistedUsage {
            fold(liveUsage)
        }

        // Adopt exact context window & single-step occupancy from the underlying
        // local CLI transcript/store when persisted Bot metadata lacks per-step
        // occupancy or carried a legacy multi-step total exceeding the window.
        if let cli = underlyingCLIUsage {
            if agg.contextWindowLimit == nil, let cw = cli.contextWindowLimit, cw > 0 {
                agg.contextWindowLimit = cw
            }
            if (agg.model == nil || agg.model?.isEmpty == true),
               let m = cli.model, !m.isEmpty {
                agg.model = m
            }
            let currentLimit = agg.resolvedContextWindowLimit()
            let currentLooksCumulative = currentLimit.map { $0 > 0 && agg.lastTurnInputTokens > $0 } ?? false
            if cli.hasContextOccupancy && cli.lastTurnInputTokens > 0,
               (agg.lastTurnInputTokens == 0 || currentLooksCumulative) {
                agg.lastTurnInputTokens = cli.lastTurnInputTokens
                agg.lastTurnCachedInputTokens = cli.lastTurnCachedInputTokens
                agg.lastTurnMeasuresCache = cli.lastTurnMeasuresCache
            }
        }

        // Guard legacy persisted daemon records where multi-step `result.usage`
        // totals were saved into `last_turn_input_tokens` (e.g. 1.5M > 1M window).
        if agg.lastTurnInputTokens > 0,
           let limit = agg.resolvedContextWindowLimit(),
           limit > 0,
           agg.lastTurnInputTokens > limit,
           lastFoldedTurnInputTokens > 0,
           agg.lastTurnInputTokens == lastFoldedTurnInputTokens {
            agg.lastTurnInputTokens = 0
            agg.lastTurnCachedInputTokens = 0
            agg.lastTurnMeasuresCache = false
        }

        return agg.hasContextData ? agg : nil
    }

    func tokenUsage(forConversationID conversationID: String) -> AgentTokenUsage? {
        let messages = cachedSnapshot(for: conversationID)?.messages ?? []
        let liveUsage = streamingBuffer.usage(for: conversationID)
        let cliUsage = underlyingCLIUsageByConversationID[conversationID]
        return Self.aggregateTokenUsage(
            messages: messages,
            liveUsage: liveUsage,
            underlyingCLIUsage: cliUsage
        )
    }

    // MARK: - Session Lifecycle

    func preloadLocalSessionsIfNeeded() {
        guard sessions.isEmpty, !loading else { return }
        refresh()
        refreshBots()
        refreshDaemonChannels()
    }

    func loadPreviewSnapshotIfNeeded(for conversationID: String) {
        guard snapshotCache[conversationID] == nil else { return }
        Task {
            guard let loaded = try? await AdeckDaemonBackend.shared.loadConversationSnapshot(
                conversationID: conversationID
            ) else { return }
            let merged = mergingOptimisticMessages(into: loaded)
            snapshotCache[conversationID] = merged
            if selectedConversationID == conversationID {
                snapshot = merged
            }
            scheduleHUDStatusSync()
        }
    }

    func refresh(limit: Int = 100) {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            self.loading = true
            defer { self.loading = false }
            do {
                let list = try await AdeckDaemonBackend.shared.loadConversations(limit: limit)
                guard !Task.isCancelled else { return }
                self.sessions = list
                self.errorCode = nil
                self.errorMessage = nil

                let targetID = self.selectedConversationID
                    .flatMap { id in list.contains(where: { $0.id == id }) ? id : nil }
                    ?? list.first?.id
                if let targetID {
                    self.selectedConversationID = targetID
                    if let snap = try? await AdeckDaemonBackend.shared.loadConversationSnapshot(
                        conversationID: targetID
                    ) {
                        let merged = self.mergingOptimisticMessages(into: snap)
                        self.snapshot = merged
                        self.snapshotCache[targetID] = merged
                    }
                } else {
                    self.selectedConversationID = nil
                    self.snapshot = nil
                }
            } catch let apiError as RemoteAPIError {
                self.errorCode = apiError.code
                self.errorMessage = AdeckDaemonFailure.message(for: apiError.code)
            } catch {
                self.errorCode = "adeck_daemon_unavailable"
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Reloads the Bot session roster from `adeck-daemon` without toggling
    /// `loading` or altering `selectedConversationID`, so newly spawned Cron,
    /// Channel, Dispatch, or CLI sessions appear in the sidebar immediately.
    func refreshSessionsList(limit: Int = 100) {
        sessionsListRefreshTask?.cancel()
        sessionsListRefreshTask = Task { [weak self] in
            guard let self else { return }
            guard let list = try? await AdeckDaemonBackend.shared.loadConversations(limit: limit) else {
                return
            }
            guard !Task.isCancelled else { return }
            self.sessions = list
            self.syncBotSessionsToHUD()
        }
    }

    func refreshIfViewing(
        conversationID: String,
        clearStreamingRunID: String? = nil,
        recordTurnOutcome: AdeckDaemonTurnOutcome? = nil
    ) {
        Task {
            if let list = try? await AdeckDaemonBackend.shared.loadConversations(limit: 100) {
                sessions = list
            }
            if let snap = try? await AdeckDaemonBackend.shared.loadConversationSnapshot(
                conversationID: conversationID
            ) {
                let merged = mergingOptimisticMessages(into: snap)
                snapshotCache[conversationID] = merged
                if selectedConversationID == conversationID || selectedConversationID == nil {
                    selectedConversationID = conversationID
                    snapshot = merged
                }
            }
            if let recordTurnOutcome, turnOutcomeByConversationID[conversationID] == nil {
                turnOutcomeByConversationID[conversationID] = recordTurnOutcome
            }
            if let clearStreamingRunID {
                // Clear the finalized streaming buffer in the exact same MainActor
                // turn as the persisted snapshot update so there is zero flicker.
                streamingBuffer.clear(conversationID: conversationID, runID: clearStreamingRunID)
            }
            if recordTurnOutcome != nil {
                syncBotSessionsToHUD()
            } else {
                scheduleHUDStatusSync()
            }
        }
    }

    func selectSession(_ conversationID: String?) {
        guard let rawID = conversationID, !rawID.isEmpty else {
            selectedConversationID = nil
            snapshot = nil
            return
        }
        let resolvedID = resolvedConversationID(for: rawID)
        selectedConversationID = resolvedID
        if let summary = sessions.first(where: { $0.id == resolvedID }) {
            selectedBotID = summary.effectiveBotID
        } else if let cached = snapshotCache[resolvedID] {
            selectedBotID = cached.effectiveBotID
        }
        if let cached = snapshotCache[resolvedID] {
            snapshot = cached
        }
        // Pending launcher conversations are created asynchronously; keep the
        // optimistic snapshot without issuing a doomed daemon fetch.
        if Self.isPendingLauncherConversationID(resolvedID) {
            return
        }
        if !sessions.contains(where: { $0.id == resolvedID }) {
            refreshSessionsList()
        }
        Task {
            do {
                let loaded = try await AdeckDaemonBackend.shared.loadConversationSnapshot(
                    conversationID: resolvedID
                )
                let merged = mergingOptimisticMessages(into: loaded)
                snapshotCache[resolvedID] = merged
                if selectedConversationID == resolvedID {
                    snapshot = merged
                    selectedBotID = merged.effectiveBotID
                    AdeckDaemonRailWorkspaceStore.shared.expandBot(merged.effectiveBotID)
                }
                if !sessions.contains(where: { $0.id == resolvedID }) {
                    refreshSessionsList()
                }
                errorCode = nil
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func createNewSession(
        title: String? = nil,
        agentID: String? = nil,
        onCreated: ((String) -> Void)? = nil
    ) {
        let resolvedBotID = (agentID ?? selectedBotID).trimmingCharacters(in: .whitespacesAndNewlines)
        let targetBotID = resolvedBotID.isEmpty ? "assistant" : resolvedBotID
        selectedBotID = targetBotID
        Task {
            do {
                let created = try await AdeckDaemonBackend.shared.createConversation(
                    title: title,
                    agentID: targetBotID
                )
                snapshotCache[created.id] = created
                selectedConversationID = created.id
                snapshot = created
                errorCode = nil
                errorMessage = nil
                if let list = try? await AdeckDaemonBackend.shared.loadConversations(limit: 100) {
                    sessions = list
                }
                onCreated?(created.id)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func renameSession(_ conversationID: String, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task {
            do {
                _ = try await AdeckDaemonBackend.shared.updateConversation(
                    conversationID: conversationID,
                    title: .some(trimmed)
                )
                refreshIfViewing(conversationID: conversationID)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func deleteSession(_ conversationID: String) {
        Task {
            do {
                _ = try await AdeckDaemonBackend.shared.deleteConversation(conversationID: conversationID)
                snapshotCache.removeValue(forKey: conversationID)
                launcherWorkspacesByConversationID.removeValue(forKey: conversationID)
                launcherTrackedConversationIDs.remove(conversationID)
                if selectedConversationID == conversationID {
                    selectedConversationID = nil
                    snapshot = nil
                }
                refresh()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Canonical continuation prompt sent when the user explicitly clicks
    /// Continue on a Bot task interrupted by an `adeck-daemon` restart.
    static let interruptedTurnContinuePrompt =
        "The previous turn was interrupted due to an Adeck service restart. Please check the current workspace state (such as `git status` and any partial changes) and continue completing the interrupted task."

    func interruptedTurn(forConversationID conversationID: String?) -> AdeckDaemonInterruptedTurn? {
        guard let conversationID, !conversationID.isEmpty else { return nil }
        return interruptedTurns.first(where: { $0.sessionID == conversationID })
    }

    func refreshInterruptedTurns() {
        Task {
            guard await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 3.0) else {
                interruptedTurns = []
                return
            }
            if let list = try? await client.fetchInterruptedTurns() {
                interruptedTurns = list
            }
        }
    }

    func continueInterruptedTurn(_ turn: AdeckDaemonInterruptedTurn) {
        interruptedTurns.removeAll(where: { $0.sessionID == turn.sessionID || $0.runID == turn.runID })
        Task {
            _ = try? await client.dismissInterruptedTurn(runID: turn.runID)
        }
        if selectedConversationID != turn.sessionID {
            selectSession(turn.sessionID)
        }
        sendMessage(
            Self.interruptedTurnContinuePrompt,
            conversationID: turn.sessionID,
            agentID: turn.agentID
        )
    }

    func dismissInterruptedTurn(_ turn: AdeckDaemonInterruptedTurn) {
        interruptedTurns.removeAll(where: { $0.runID == turn.runID })
        Task {
            _ = try? await client.dismissInterruptedTurn(runID: turn.runID)
        }
    }

    // MARK: - Messaging & Turns

    /// Merges still-unconfirmed optimistic user messages into a newly loaded
    /// daemon snapshot, absorbing any entry whose `clientOperationID` landed or
    /// whose normalized text appeared in a persisted user message beyond the
    /// submission's baseline count (so legacy daemons without `client_operation_id`
    /// never trap zombie optimistic copies at the bottom of the thread).
    static func reconcileOptimisticEntries(
        pending: [PendingOptimisticMessage],
        into snap: AdeckDaemonConversationSnapshot
    ) -> (snapshot: AdeckDaemonConversationSnapshot, remaining: [PendingOptimisticMessage]) {
        guard !pending.isEmpty else { return (snap, []) }

        let persistedUsers = snap.messages.filter { msg in
            msg.role == .user && !msg.id.hasPrefix("optimistic-") && msg.status != .pending
        }
        var consumedIndices = Set<Int>()
        var remaining: [PendingOptimisticMessage] = []
        remaining.reserveCapacity(pending.count)

        for entry in pending {
            if let opID = entry.message.clientOperationID, !opID.isEmpty,
               let matchIndex = persistedUsers.indices.first(where: { idx in
                   !consumedIndices.contains(idx) && persistedUsers[idx].clientOperationID == opID
               }) {
                consumedIndices.insert(matchIndex)
                continue
            }

            let needle = entry.message.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !needle.isEmpty,
               entry.baselineUserMessageCount < persistedUsers.count,
               let matchIndex = (entry.baselineUserMessageCount..<persistedUsers.count).first(where: { idx in
                   !consumedIndices.contains(idx)
                       && persistedUsers[idx].content.trimmingCharacters(in: .whitespacesAndNewlines) == needle
               }) {
                consumedIndices.insert(matchIndex)
                continue
            }

            remaining.append(entry)
        }

        guard !remaining.isEmpty else { return (snap, []) }

        let existingIDs = Set(snap.messages.map(\.id))
        let existingOpIDs = Set(snap.messages.compactMap { msg -> String? in
            guard let opID = msg.clientOperationID, !opID.isEmpty else { return nil }
            return opID
        })
        let toAppend = remaining.map(\.message).filter { msg in
            if existingIDs.contains(msg.id) { return false }
            if let opID = msg.clientOperationID, !opID.isEmpty, existingOpIDs.contains(opID) {
                return false
            }
            return true
        }
        guard !toAppend.isEmpty else { return (snap, remaining) }
        var updated = snap
        updated.messages.append(contentsOf: toAppend)
        return (updated, remaining)
    }

    /// Backwards-compatible convenience overload for callers/tests without an
    /// explicit baseline user message count.
    static func reconcileOptimisticMessages(
        pending: [AdeckDaemonMessage],
        into snap: AdeckDaemonConversationSnapshot
    ) -> (snapshot: AdeckDaemonConversationSnapshot, remaining: [AdeckDaemonMessage]) {
        let wrapped = pending.map { PendingOptimisticMessage(message: $0, baselineUserMessageCount: 0) }
        let result = reconcileOptimisticEntries(pending: wrapped, into: snap)
        return (result.snapshot, result.remaining.map(\.message))
    }

    private func mergingOptimisticMessages(
        into snap: AdeckDaemonConversationSnapshot
    ) -> AdeckDaemonConversationSnapshot {
        let pending = pendingOptimisticMessagesByConversationID[snap.id] ?? []
        let reconciled = Self.reconcileOptimisticEntries(pending: pending, into: snap)
        if reconciled.remaining.isEmpty {
            pendingOptimisticMessagesByConversationID.removeValue(forKey: snap.id)
        } else {
            pendingOptimisticMessagesByConversationID[snap.id] = reconciled.remaining
        }
        return reconciled.snapshot
    }

    private func removeOptimisticMessage(operationID: String, conversationID: String) {
        let optimisticID = "optimistic-\(operationID)"
        if var list = pendingOptimisticMessagesByConversationID[conversationID] {
            list.removeAll { $0.message.id == optimisticID || $0.message.clientOperationID == operationID }
            if list.isEmpty {
                pendingOptimisticMessagesByConversationID.removeValue(forKey: conversationID)
            } else {
                pendingOptimisticMessagesByConversationID[conversationID] = list
            }
        }
        if var cached = snapshotCache[conversationID] {
            cached.messages.removeAll { $0.id == optimisticID }
            snapshotCache[conversationID] = cached
            if selectedConversationID == conversationID {
                snapshot = cached
            }
        } else if var current = snapshot, current.id == conversationID {
            current.messages.removeAll { $0.id == optimisticID }
            snapshot = current
        }
    }

    func sendMessage(
        _ explicitText: String? = nil,
        conversationID: String? = nil,
        agentID: String? = nil,
        executionOverrides: AdeckDaemonTurnExecutionOverrides? = nil
    ) {
        let text = (explicitText ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let wasDraftSubmission = (explicitText == nil)
        if wasDraftSubmission {
            draft = ""
        }
        inFlightSubmissionCount += 1
        isSubmitting = true
        errorCode = nil
        errorMessage = nil
        let targetID = conversationID ?? selectedConversationID
        if let targetID {
            interruptedTurns.removeAll(where: { $0.sessionID == targetID })
        }
        let targetBotID = agentID
            ?? targetID.flatMap { id in sessions.first(where: { $0.id == id })?.agentID }
            ?? targetID.flatMap { snapshotCache[$0]?.agentID }
            ?? selectedBotID
        let expectedVersion = targetID.flatMap { cachedSnapshot(for: $0)?.version } ?? snapshot?.version ?? 0
        let operationID = UUID().uuidString.lowercased()

        // Frame-0 optimistic commit: show the user's message bubble immediately
        // before waiting for the daemon HTTP round-trip or snapshot reload.
        if let targetID,
           var existing = snapshotCache[targetID] ?? (snapshot?.id == targetID ? snapshot : nil) {
            let baselineUserCount = existing.messages.filter {
                $0.role == .user && !$0.id.hasPrefix("optimistic-") && $0.status != .pending
            }.count
            let nowISO = ISO8601DateFormatter().string(from: Date())
            let optimistic = AdeckDaemonMessage(
                id: "optimistic-\(operationID)",
                runID: nil,
                ordinal: (existing.messages.map(\.ordinal).max() ?? 0) + 1,
                role: .user,
                content: text,
                status: .pending,
                revision: 1,
                clientOperationID: operationID,
                createdAt: nowISO,
                updatedAt: nowISO
            )
            pendingOptimisticMessagesByConversationID[targetID, default: []].append(
                PendingOptimisticMessage(
                    message: optimistic,
                    baselineUserMessageCount: baselineUserCount
                )
            )
            existing.messages.append(optimistic)
            snapshotCache[targetID] = existing
            if selectedConversationID == targetID {
                snapshot = existing
            }
        }

        Task {
            defer {
                inFlightSubmissionCount = max(0, inFlightSubmissionCount - 1)
                isSubmitting = inFlightSubmissionCount > 0
            }
            do {
                let submission = try await AdeckDaemonBackend.shared.submitMessage(
                    text: text,
                    operationID: operationID,
                    expectedVersion: expectedVersion,
                    conversationID: targetID,
                    agentID: targetBotID,
                    executionOverrides: executionOverrides
                )
                selectedConversationID = submission.conversationID
                turnOutcomeByConversationID.removeValue(forKey: submission.conversationID)
                refreshIfViewing(conversationID: submission.conversationID)
            } catch let apiError as RemoteAPIError {
                if let targetID {
                    removeOptimisticMessage(operationID: operationID, conversationID: targetID)
                }
                if wasDraftSubmission, draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    draft = text
                }
                errorCode = apiError.code
                errorMessage = AdeckDaemonFailure.message(for: apiError.code)
            } catch {
                if let targetID {
                    removeOptimisticMessage(operationID: operationID, conversationID: targetID)
                }
                if wasDraftSubmission, draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    draft = text
                }
                errorCode = "adeck_daemon_runtime_failed"
                errorMessage = error.localizedDescription
            }
        }
    }

    func stopRun() {
        guard let conversationID = selectedConversationID ?? snapshot?.id else {
            Task { await AdeckDaemonRuntime.shared.stop() }
            return
        }
        cancelConversationRun(conversationID)
    }

    func cancelConversationRun(_ conversationID: String) {
        let rawTrimmed = conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTrimmed.isEmpty else { return }
        let trimmed = resolvedConversationID(for: rawTrimmed)

        if Self.isPendingLauncherConversationID(trimmed) {
            cancelledPendingLauncherIDs.insert(trimmed)
            if var pending = snapshotCache[trimmed] {
                pending.activeRun = nil
                snapshotCache[trimmed] = pending
                if selectedConversationID == trimmed {
                    snapshot = pending
                }
            }
            return
        }

        let runID = snapshotCache[trimmed]?.activeRun?.id
            ?? snapshot?.activeRun?.id
            ?? streamingBuffer.activeRunID(for: trimmed)
            ?? ""

        // Optimistically clear live streaming UI on frame 0 so Stop always feels
        // immediate for both desktop-initiated and external (Cron/Channel/Mobile) turns.
        let externalRunID = "external-\(trimmed)"
        if let activeSlotRunID = streamingBuffer.activeRunID(for: trimmed) {
            streamingBuffer.clear(conversationID: trimmed, runID: activeSlotRunID)
        }
        streamingBuffer.clear(conversationID: trimmed, runID: externalRunID)
        turnOutcomeByConversationID[trimmed] = .interrupted(at: Date())
        syncBotSessionsToHUD()

        Task {
            try? await AdeckDaemonBackend.shared.cancelRun(
                conversationID: trimmed,
                runID: runID
            )
            refreshIfViewing(conversationID: trimmed)
            refreshAttentions()
            refreshDispatches()
            refreshCronJobs()
            AdeckDaemonDebugStore.shared.refreshNow()
            flashBanner(String(localized: "Stopped running task."))
        }
    }

    // MARK: - AgenticLauncher Integration

    @discardableResult
    func startLauncherConversation(
        prompt: String,
        title: String? = nil,
        workingDirectory: String?,
        agentID: String? = nil,
        onConversationReady: ((String) -> Void)? = nil,
        onError: ((String) -> Void)? = nil
    ) -> String? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let resolvedTitle: String = {
            let candidate = (title ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n", with: " ")
            if !candidate.isEmpty {
                return String(candidate.prefix(48))
            }
            return String(trimmed.replacingOccurrences(of: "\n", with: " ").prefix(48))
        }()
        let resolvedBotID = (agentID ?? selectedBotID).trimmingCharacters(in: .whitespacesAndNewlines)
        let targetBotID = resolvedBotID.isEmpty ? "assistant" : resolvedBotID

        // Frame-0 optimistic commit: immediately create a local pending
        // conversation snapshot with the user's message and active thinking
        // run so AgenticLauncher transitions directly into the chat view
        // without flashing back to its root home screen.
        let pendingID = Self.pendingLauncherConversationPrefix + UUID().uuidString.lowercased()
        let operationID = UUID().uuidString.lowercased()
        let pending = Self.makePendingLauncherSnapshot(
            pendingID: pendingID,
            title: resolvedTitle,
            prompt: trimmed,
            operationID: operationID,
            agentID: targetBotID
        )
        if let workingDirectory, !workingDirectory.isEmpty {
            launcherWorkspacesByConversationID[pendingID] = workingDirectory
        }
        launcherTrackedConversationIDs.insert(pendingID)
        pendingOptimisticMessagesByConversationID[pendingID] = [
            PendingOptimisticMessage(message: pending.userMessage, baselineUserMessageCount: 0)
        ]
        snapshotCache[pendingID] = pending.snapshot
        selectedConversationID = pendingID
        selectedBotID = targetBotID
        snapshot = pending.snapshot
        errorCode = nil
        errorMessage = nil

        Task {
            do {
                let created = try await AdeckDaemonBackend.shared.createConversation(
                    title: resolvedTitle,
                    agentID: targetBotID,
                    workspace: workingDirectory
                )
                if cancelledPendingLauncherIDs.remove(pendingID) != nil {
                    cleanupPendingLauncherState(pendingID: pendingID)
                    Task {
                        _ = try? await AdeckDaemonBackend.shared.deleteConversation(
                            conversationID: created.id
                        )
                    }
                    return
                }
                let submission = try await AdeckDaemonBackend.shared.submitMessage(
                    text: trimmed,
                    operationID: operationID,
                    expectedVersion: created.version,
                    conversationID: created.id,
                    agentID: targetBotID
                )

                let carriedPending = pendingOptimisticMessagesByConversationID.removeValue(forKey: pendingID)
                    ?? [PendingOptimisticMessage(message: pending.userMessage, baselineUserMessageCount: 0)]
                pendingOptimisticMessagesByConversationID[created.id] = carriedPending
                var seededCreated = Self.reconcileOptimisticEntries(
                    pending: carriedPending,
                    into: created
                ).snapshot
                seededCreated.activeRun = submission.run

                if let workspace = launcherWorkspacesByConversationID.removeValue(forKey: pendingID)
                    ?? workingDirectory,
                   !workspace.isEmpty {
                    launcherWorkspacesByConversationID[created.id] = workspace
                }
                launcherTrackedConversationIDs.remove(pendingID)
                launcherTrackedConversationIDs.insert(created.id)
                turnOutcomeByConversationID.removeValue(forKey: created.id)
                recordPendingLauncherRedirect(from: pendingID, to: created.id)
                snapshotCache.removeValue(forKey: pendingID)
                snapshotCache[created.id] = seededCreated
                if selectedConversationID == pendingID {
                    selectedConversationID = created.id
                    snapshot = seededCreated
                }
                onConversationReady?(created.id)
                refreshIfViewing(conversationID: created.id)
            } catch {
                cleanupPendingLauncherState(pendingID: pendingID)
                onError?(error.localizedDescription)
            }
        }
        return pendingID
    }

    private func cleanupPendingLauncherState(pendingID: String) {
        snapshotCache.removeValue(forKey: pendingID)
        pendingOptimisticMessagesByConversationID.removeValue(forKey: pendingID)
        launcherWorkspacesByConversationID.removeValue(forKey: pendingID)
        launcherTrackedConversationIDs.remove(pendingID)
        cancelledPendingLauncherIDs.remove(pendingID)
        if selectedConversationID == pendingID {
            selectedConversationID = nil
            snapshot = nil
        }
    }

    func sendLauncherFollowUp(conversationID: String, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let targetID = resolvedConversationID(for: conversationID)
        guard !Self.isPendingLauncherConversationID(targetID) else { return }

        launcherTrackedConversationIDs.insert(targetID)
        turnOutcomeByConversationID.removeValue(forKey: targetID)
        errorCode = nil
        errorMessage = nil

        let operationID = UUID().uuidString.lowercased()
        let optimisticRunID = "pending-run-\(operationID)"
        let expectedVersion = snapshotCache[targetID]?.version ?? 1

        // Frame-0 optimistic commit for launcher chat follow-ups.
        if var existing = snapshotCache[targetID] ?? (snapshot?.id == targetID ? snapshot : nil) {
            let baselineUserCount = existing.messages.filter {
                $0.role == .user && !$0.id.hasPrefix("optimistic-") && $0.status != .pending
            }.count
            let nowISO = ISO8601DateFormatter().string(from: Date())
            let optimistic = AdeckDaemonMessage(
                id: "optimistic-\(operationID)",
                runID: optimisticRunID,
                ordinal: (existing.messages.map(\.ordinal).max() ?? 0) + 1,
                role: .user,
                content: trimmed,
                status: .pending,
                revision: 1,
                clientOperationID: operationID,
                createdAt: nowISO,
                updatedAt: nowISO
            )
            let optimisticRun = AdeckDaemonRun(
                id: optimisticRunID,
                userMessageID: optimistic.id,
                assistantMessageID: "pending-assistant-\(operationID)",
                state: .running,
                submissionOperationID: operationID,
                dispatchGeneration: 1,
                errorCode: nil,
                createdAt: nowISO,
                updatedAt: nowISO,
                startedAt: nowISO,
                finishedAt: nil
            )
            pendingOptimisticMessagesByConversationID[targetID, default: []].append(
                PendingOptimisticMessage(
                    message: optimistic,
                    baselineUserMessageCount: baselineUserCount
                )
            )
            existing.messages.append(optimistic)
            existing.activeRun = optimisticRun
            snapshotCache[targetID] = existing
            if selectedConversationID == targetID {
                snapshot = existing
            }
        }

        Task {
            do {
                _ = try await AdeckDaemonBackend.shared.submitMessage(
                    text: trimmed,
                    operationID: operationID,
                    expectedVersion: expectedVersion,
                    conversationID: targetID
                )
                refreshIfViewing(conversationID: targetID)
            } catch {
                removeOptimisticMessage(operationID: operationID, conversationID: targetID)
                if var cached = snapshotCache[targetID], cached.activeRun?.id == optimisticRunID {
                    cached.activeRun = nil
                    snapshotCache[targetID] = cached
                    if selectedConversationID == targetID {
                        snapshot = cached
                    }
                }
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Runtime Callbacks

    func applyRuntimeOutput(conversationID: String, runID: String, content: String) {
        guard var snap = snapshotCache[conversationID] ?? (snapshot?.id == conversationID ? snapshot : nil) else {
            return
        }
        let now = ISO8601DateFormatter().string(from: Date())
        let msg = AdeckDaemonMessage(
            id: "stream-\(runID)",
            runID: runID,
            ordinal: snap.messages.count + 1,
            role: .assistant,
            content: content,
            status: .streaming,
            revision: 1,
            clientOperationID: nil,
            createdAt: now,
            updatedAt: now
        )
        var msgs = snap.messages.filter { $0.id != msg.id }
        msgs.append(msg)
        snap = AdeckDaemonConversationSnapshot(
            id: snap.id,
            deviceID: snap.deviceID,
            title: snap.title,
            version: snap.version,
            latestEventSequence: snap.latestEventSequence,
            messages: msgs,
            activeRun: snap.activeRun,
            actions: snap.actions,
            plan: snap.plan,
            adeckDaemonProjectID: snap.adeckDaemonProjectID,
            host: snap.host,
            pinned: snap.pinned,
            createdAt: snap.createdAt,
            updatedAt: now,
            agentID: snap.agentID,
            channelID: snap.channelID,
            channelKind: snap.channelKind,
            transcriptAgentID: snap.transcriptAgentID,
            transcriptPath: snap.transcriptPath,
            liveTranscriptTurn: snap.liveTranscriptTurn
        )
        snapshotCache[conversationID] = snap
        if selectedConversationID == conversationID {
            snapshot = snap
        }
    }

    func reportRuntimeError(_ message: String) {
        errorCode = "adeck_daemon_runtime_failed"
        errorMessage = message
    }

    func runtimeDidFinish(
        conversationID: String,
        runID: String? = nil,
        canceled: Bool = false,
        failed: Bool = false
    ) {
        launcherTrackedConversationIDs.remove(conversationID)
        let outcome: AdeckDaemonTurnOutcome = (canceled || failed)
            ? .interrupted(at: Date())
            : .completed(at: Date())
        if turnOutcomeByConversationID[conversationID] == nil {
            turnOutcomeByConversationID[conversationID] = outcome
        }
        if canceled || failed, let runID {
            streamingBuffer.clear(conversationID: conversationID, runID: runID)
        }
        syncBotSessionsToHUD()
        refreshIfViewing(conversationID: conversationID, clearStreamingRunID: runID)
        refreshDispatches()
    }

    func clearForLogout() {
        // Local Rust AdeckDaemon sessions are independent of Remote Access sign-in.
    }

    // MARK: - Rust Daemon Cron v2 (Bot-Bound Scheduled Tasks), Dispatches & Channels

    /// Scheduled tasks currently bound to a specific Bot.
    func cronJobs(forBotID botID: String) -> [AdeckDaemonClient.DaemonCronJob] {
        let normalized = botID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effective = normalized.isEmpty ? "assistant" : normalized
        return cronJobs.filter { $0.effectiveBotID.lowercased() == effective }
    }

    /// Number of enabled scheduled tasks bound to a specific Bot.
    func enabledCronJobCount(forBotID botID: String) -> Int {
        cronJobs(forBotID: botID).filter(\.enabled).count
    }

    /// Total count of enabled scheduled tasks across all Bots.
    var totalEnabledCronJobCount: Int {
        cronJobs.filter(\.enabled).count
    }

    /// Resolves the owning Bot profile for a scheduled task.
    func bot(forCronJob job: AdeckDaemonClient.DaemonCronJob) -> VaultAgentProfile? {
        let targetID = job.effectiveBotID.lowercased()
        return bots.first(where: { $0.id.lowercased() == targetID })
            ?? bots.first(where: { $0.id == "assistant" })
    }

    func refreshCronJobs() {
        Task {
            guard await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 3.0) else { return }
            if let jobs = try? await client.listCronJobs() {
                cronJobs = jobs
            }
        }
    }

    @discardableResult
    func saveCronJob(
        editingJobID: String?,
        draft: AdeckDaemonClient.DaemonCronJobDraft
    ) async throws -> AdeckDaemonClient.DaemonCronJob {
        guard await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 3.0) else {
            throw NSError(
                domain: "AdeckDaemonStore",
                code: 503,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "AdeckDaemon is not running.")]
            )
        }
        let saved: AdeckDaemonClient.DaemonCronJob
        if let editingJobID, !editingJobID.isEmpty {
            saved = try await client.updateCronJob(id: editingJobID, draft: draft)
            flashBanner(String(localized: "Scheduled task updated."))
        } else {
            saved = try await client.createCronJob(draft)
            flashBanner(String(localized: "Scheduled task created."))
        }
        if let jobs = try? await client.listCronJobs() {
            cronJobs = jobs
        } else {
            refreshCronJobs()
        }
        return saved
    }

    func createCronJob(
        name: String,
        prompt: String,
        workspacePath: String,
        cronExpr: String?,
        intervalSecs: Int?,
        agentID: String = "assistant",
        executor: String? = nil,
        targetID: String = "local"
    ) {
        Task {
            guard await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 3.0) else { return }
            do {
                _ = try await client.createCronJob(
                    name: name,
                    prompt: prompt,
                    workspacePath: workspacePath,
                    executor: executor ?? AdeckDaemonSettings.shared.driverEngineID,
                    targetID: targetID,
                    agentID: agentID,
                    intervalSecs: intervalSecs,
                    cronExpr: cronExpr,
                    enabled: true
                )
                refreshCronJobs()
                flashBanner(String(localized: "Scheduled task created."))
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func reassignCronJob(id: String, toBotID botID: String) {
        Task {
            guard await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 3.0) else { return }
            do {
                _ = try await client.reassignCronJob(id: id, agentID: botID)
                refreshCronJobs()
                flashBanner(String(localized: "Scheduled task moved to another Bot."))
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func loadCronRuns(jobID: String) {
        Task {
            guard AdeckDaemonSupervisor.shared.status.isRunning else { return }
            if let runs = try? await client.listCronRuns(jobID: jobID) {
                cronRunsByJobID[jobID] = runs
            }
        }
    }

    func toggleCronJob(id: String, enabled: Bool) {
        Task {
            try? await client.toggleCronJob(id: id, enabled: enabled)
            refreshCronJobs()
        }
    }

    func runCronJobNow(id: String) {
        // `POST /v1/cron/{id}/run` holds the HTTP response until the scheduled
        // run finishes; kick off a short follow-up sync so the newly created
        // session and live run row appear in the sidebar immediately even if
        // SSE is reconnecting.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self, !Task.isCancelled else { return }
            self.refreshCronJobs()
            self.loadCronRuns(jobID: id)
            self.refreshSessionsList()
        }
        Task {
            do {
                try await client.runCronJobNow(id: id)
                refreshCronJobs()
                loadCronRuns(jobID: id)
                refresh()
                flashBanner(String(localized: "Scheduled task executed."))
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func stopCronJob(id: String) {
        Task {
            do {
                try await client.stopCronJob(id: id)
                refreshCronJobs()
                loadCronRuns(jobID: id)
                refreshAttentions()
                refreshDispatches()
                refresh()
                AdeckDaemonDebugStore.shared.refreshNow()
                flashBanner(String(localized: "Stopped scheduled task."))
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func deleteCronJob(id: String) {
        Task {
            try? await client.deleteCronJob(id: id)
            cronRunsByJobID.removeValue(forKey: id)
            refreshCronJobs()
            flashBanner(String(localized: "Scheduled task deleted."))
        }
    }

    func refreshDispatches() {
        Task {
            guard AdeckDaemonSupervisor.shared.status.isRunning else { return }
            if let items = try? await client.listDispatches(activeOnly: false) {
                dispatches = items
            }
        }
    }

    func inspectDispatch(id: String) {
        Task {
            guard await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 3.0) else { return }
            if let detail = try? await client.fetchDispatchDetail(id: id) {
                inspectedDispatch = detail
            }
        }
    }

    func clearInspectedDispatch() {
        inspectedDispatch = nil
    }

    func steerDispatch(id: String, message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task {
            do {
                try await client.steerDispatch(id: id, message: trimmed)
                flashBanner(String(localized: "Guidance sent to worker."))
                inspectDispatch(id: id)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func followupDispatch(id: String, prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task {
            do {
                let updated = try await client.followupDispatch(id: id, prompt: trimmed)
                inspectedDispatch = updated
                refreshDispatches()
                flashBanner(String(localized: "Follow-up dispatched."))
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func copyDispatchAttachCommand(id: String) {
        Task {
            do {
                let command = try await client.fetchDispatchAttachCommand(id: id)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                flashBanner(String(localized: "Copied attach command."))
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func stopDispatch(id: String) {
        Task {
            try? await client.stopDispatch(id: id)
            refreshDispatches()
            if inspectedDispatch?.id == id {
                inspectDispatch(id: id)
            }
        }
    }

    // MARK: - Rust Daemon Targets (Local & SSH Inject 2.0)

    func refreshTargets() {
        Task {
            guard await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 3.0) else {
                targets = []
                return
            }
            if let list = try? await client.fetchTargets() {
                targets = list
            }
        }
    }

    func createTarget(
        name: String,
        host: String,
        user: String?,
        port: Int?,
        identityFile: String?,
        autoConnect: Bool
    ) {
        Task {
            guard await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 5.0) else {
                errorMessage = String(localized: "Local Adeck Daemon service is unavailable.")
                return
            }
            do {
                let targetID = UUID().uuidString
                let created = try await client.createTarget(
                    id: targetID,
                    name: name,
                    host: host,
                    user: user,
                    port: port,
                    identityFile: identityFile,
                    injectMode: "scoped",
                    autoConnect: autoConnect
                )
                // Keep Settings → Remote SSH in sync as the single canonical SSH host list.
                if AdeckHUDManager.shared.remoteHost(matchingHostIdOrAddress: created.id) == nil,
                   AdeckHUDManager.shared.remoteHost(matchingHostIdOrAddress: host) == nil {
                    AdeckHUDManager.shared.addOrUpdateRemoteHost(RemoteHost(
                        id: created.id,
                        name: name,
                        host: host,
                        user: user ?? "",
                        port: port,
                        identityFile: identityFile ?? "",
                        autoConnect: autoConnect
                    ))
                }
                refreshTargets()
                flashBanner(String(localized: "Target added."))
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func runTargetAction(id: String, action: String, body: [String: Any] = [:]) {
        Task {
            guard await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 5.0) else { return }
            do {
                try await client.performTargetAction(id: id, action: action, body: body)
                refreshTargets()
                flashBanner(String(localized: "Target action completed (\(action))."))
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func deleteTarget(id: String) {
        Task {
            try? await client.deleteTarget(id: id)
            if AdeckHUDManager.shared.remoteHost(matchingHostIdOrAddress: id) != nil {
                AdeckHUDManager.shared.removeRemoteHost(id: id)
            }
            refreshTargets()
        }
    }

    // MARK: - Open Attentions (Approvals / Worker Questions)

    func refreshAttentions() {
        Task {
            guard AdeckDaemonSupervisor.shared.status.isRunning else {
                openAttentions = []
                return
            }
            if let items = try? await client.listAttentions(openOnly: true) {
                openAttentions = items
            }
        }
    }

    func resolveAttention(id: String, allow: Bool, answer: String? = nil) {
        Task {
            do {
                try await client.resolveAttention(id: id, allow: allow, answer: answer)
                refreshAttentions()
                refreshDispatches()
                flashBanner(allow ? String(localized: "Approved.") : String(localized: "Dismissed."))
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Live SSE Event Stream (Active Only While Window Visible)

    func acquireEventStream(token: String) {
        eventStreamConsumerTokens.insert(token)
        startEventStream()
    }

    func releaseEventStream(token: String) {
        eventStreamConsumerTokens.remove(token)
        if eventStreamConsumerTokens.isEmpty {
            stopEventStream()
        }
    }

    func startEventStream() {
        guard eventStreamTask == nil else { return }
        eventStreamTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let ready = await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 4.0)
                guard ready, !Task.isCancelled else {
                    try? await Task.sleep(for: .seconds(3))
                    continue
                }
                let skipBacklog = self.lastEventSeq == 0
                self.eventStreamConnectedAt = Date()
                self.refreshInterruptedTurns()
                self.refreshSessionsList()
                do {
                    for try await event in self.client.streamEvents(
                        sinceSeq: self.lastEventSeq,
                        skipBacklog: skipBacklog
                    ) {
                        guard !Task.isCancelled else { break }
                        if event.seq > self.lastEventSeq {
                            self.lastEventSeq = event.seq
                        }
                        self.handleDaemonEvent(event)
                    }
                } catch {
                    if Task.isCancelled { break }
                }
                // Clear orphaned external streaming slots on disconnect as
                // interrupted rather than completed so daemon restarts never
                // leave stale spinners or fire false Agent Finished popups.
                let orphanedIDs = self.streamingBuffer.clearExternalStreams()
                if !orphanedIDs.isEmpty {
                    let interruptedAt = Date()
                    for id in orphanedIDs where self.turnOutcomeByConversationID[id] == nil {
                        self.turnOutcomeByConversationID[id] = .interrupted(at: interruptedAt)
                    }
                    self.syncBotSessionsToHUD()
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func stopEventStream() {
        eventStreamTask?.cancel()
        eventStreamTask = nil
        liveStreamStatus = nil
    }

    private func handleDaemonEvent(_ event: AdeckDaemonClient.DaemonEvent) {
        AdeckDaemonDebugStore.shared.recordDaemonEvent(event)
        let type = event.eventType.lowercased()
        if type.hasPrefix("passive_session.") {
            return
        }
        // Ignore historical SQLite backlog events replayed by an older daemon
        // binary on connect so past turns never start live streaming slots or
        // trigger stale Agent Finished notifications.
        if AdeckDaemonHUDNotificationPolicy.isHistoricalBacklogEvent(
            rawJSON: event.rawJSON,
            streamConnectedAt: eventStreamConnectedAt
        ) {
            return
        }
        if type == "turn.interrupted_by_restart" || type == "turn.interrupted_dismissed" {
            refreshInterruptedTurns()
            return
        }
        if type == "turn.delta" || type == "turn.status" || type == "turn.activity" || type == "turn.usage" || type == "turn.started" || type == "turn.reset" {
            let eventSessionID = Self.extractSessionID(from: event.rawJSON)
            if type == "turn.started", let sid = eventSessionID {
                interruptedTurns.removeAll(where: { $0.sessionID == sid })
            }
            handleExternalTurnStreamEvent(type: type, rawJSON: event.rawJSON)
            if AdeckDaemonSessionSyncPolicy.shouldRefreshSessionsList(
                eventType: type,
                sessionID: eventSessionID,
                knownSessionIDs: Set(sessions.map(\.id))
            ) {
                refreshSessionsList()
            }
            return
        }
        if type == "cloud.auth_changed" {
            Task { @MainActor in
                await RemoteAccessController.shared.syncAuthFromAdeckDaemon(
                    allowLegacyMigration: false,
                    ensureDaemon: false
                )
                await PersonalAIVaultService.shared.reconcileExperimentalGateWithDaemon()
            }
            return
        }
        if type == "cloud.sync_state" {
            if let data = event.rawJSON.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let payload = obj["payload"],
               let payloadData = try? JSONSerialization.data(withJSONObject: payload),
               let status = try? JSONDecoder().decode(AdeckDaemonCloudStatus.self, from: payloadData) {
                Task { @MainActor in
                    if ExperimentalFeaturesSettings.isPersonalAIVaultEnabled() {
                        PersonalAIVaultService.shared.applyDaemonCloudStatusSnapshot(status)
                    } else if status.configured && status.autoSyncEnabled {
                        await PersonalAIVaultService.shared.pauseDaemonAutoSyncIfDisabled()
                    }
                }
            } else {
                Task { @MainActor in
                    await PersonalAIVaultService.shared.reconcileExperimentalGateWithDaemon()
                }
            }
            return
        }
        if type == "cloud.synced" {
            Task { @MainActor in
                if ExperimentalFeaturesSettings.isPersonalAIVaultEnabled() {
                    await PersonalAIVaultService.shared.refreshLocalDaemon()
                    await PersonalAIVaultService.shared.refreshCloudProjects(force: false)
                } else {
                    await PersonalAIVaultService.shared.pauseDaemonAutoSyncIfDisabled()
                }
            }
            return
        }
        if type.hasPrefix("agent.") {
            refreshBots()
            if type == "agent.deleted" {
                refreshCronJobs()
            }
            return
        }
        if type.hasPrefix("channel.") && type != "channel.inbound" {
            refreshDaemonChannels()
            return
        }
        if type == "channel.inbound" {
            if let convID = selectedConversationID {
                refreshIfViewing(conversationID: convID)
            } else {
                refresh()
            }
            return
        }
        if type.contains("dispatch") {
            liveStreamStatus = type.replacingOccurrences(of: "_", with: " ")
            refreshDispatches()
            if AdeckDaemonSessionSyncPolicy.shouldRefreshSessionsList(
                eventType: type,
                sessionID: Self.extractSessionID(from: event.rawJSON),
                knownSessionIDs: Set(sessions.map(\.id))
            ) {
                refreshSessionsList()
            }
            if let inspected = inspectedDispatch {
                inspectDispatch(id: inspected.id)
            }
        } else if type.contains("attention") {
            refreshAttentions()
        } else if type.contains("cron") {
            let eventSessionID = Self.extractSessionID(from: event.rawJSON)
            if type == "cron.fired", let sid = eventSessionID {
                turnOutcomeByConversationID.removeValue(forKey: sid)
            }
            refreshCronJobs()
            for trackedJobID in cronRunsByJobID.keys {
                loadCronRuns(jobID: trackedJobID)
            }
            if AdeckDaemonSessionSyncPolicy.shouldRefreshSessionsList(
                eventType: type,
                sessionID: eventSessionID,
                knownSessionIDs: Set(sessions.map(\.id))
            ) {
                refreshSessionsList()
            }
        } else if type.contains("target") {
            refreshTargets()
        } else if type.contains("turn") || type.contains("message") || type.contains("session") {
            let terminalKind = AdeckDaemonHUDNotificationPolicy.terminalTurnKind(for: type)
            let eventSessionID = Self.extractSessionID(from: event.rawJSON)
            let targetConvID = eventSessionID ?? selectedConversationID
            if let convID = targetConvID {
                let externalRunID = "external-\(convID)"
                let isDesktopManaged = AdeckDaemonRuntime.shared.isRunningSync(conversationID: convID)
                let clearRunID = (terminalKind != nil || streamingBuffer.activeRunID(for: convID) == externalRunID)
                    ? externalRunID
                    : nil
                if let terminalKind, !isDesktopManaged {
                    switch terminalKind {
                    case .completed:
                        // Reload the persisted snapshot before stamping completion
                        // and clearing the streaming slot so the HUD notification
                        // displays the fresh turn's user prompt and assistant reply.
                        refreshIfViewing(
                            conversationID: convID,
                            clearStreamingRunID: clearRunID,
                            recordTurnOutcome: .completed(at: Date())
                        )
                    case .interrupted:
                        if turnOutcomeByConversationID[convID] == nil {
                            turnOutcomeByConversationID[convID] = .interrupted(at: Date())
                        }
                        if let clearRunID {
                            streamingBuffer.clear(conversationID: convID, runID: clearRunID)
                        }
                        syncBotSessionsToHUD()
                        refreshIfViewing(conversationID: convID)
                    }
                } else {
                    refreshIfViewing(conversationID: convID, clearStreamingRunID: clearRunID)
                }
            }
            if terminalKind != nil {
                liveStreamStatus = nil
                NotificationCenter.default.post(
                    name: AdeckDaemonTokenUsageReader.didUpdateNotification,
                    object: nil
                )
            } else {
                liveStreamStatus = type.replacingOccurrences(of: "_", with: " ")
            }
        }
    }

    private static func extractSessionID(from rawJSON: String) -> String? {
        guard let data = rawJSON.data(using: .utf8),
              let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let payload = (envelope["payload"] as? [String: Any]) ?? envelope
        return (envelope["session_id"] as? String) ?? (payload["session_id"] as? String)
    }

    /// Streams turns initiated outside the macOS UI (e.g. Feishu/WeChat/Cron/CLI)
    /// into that session's dedicated streaming slot without conflicting with any
    /// concurrent desktop sessions running on the same or other Bots.
    private func handleExternalTurnStreamEvent(type: String, rawJSON: String) {
        guard let data = rawJSON.data(using: .utf8),
              let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        let payload = (envelope["payload"] as? [String: Any]) ?? envelope
        guard let convID = (envelope["session_id"] as? String) ?? (payload["session_id"] as? String),
              !convID.isEmpty,
              !AdeckDaemonRuntime.shared.isRunningSync(conversationID: convID) else {
            return
        }

        let externalRunID = "external-\(convID)"
        switch type {
        case "turn.started":
            turnOutcomeByConversationID.removeValue(forKey: convID)
            streamingBuffer.begin(conversationID: convID, runID: externalRunID)
            streamingBuffer.setStatus(String(localized: "Thinking…"), conversationID: convID, runID: externalRunID)
            syncBotSessionsToHUD()
        case "turn.delta":
            if let delta = payload["delta"] as? String, !delta.isEmpty {
                streamingBuffer.appendDelta(delta, conversationID: convID, runID: externalRunID)
            }
        case "turn.status":
            if let status = payload["status"] as? String, !status.isEmpty {
                streamingBuffer.setStatus(status, conversationID: convID, runID: externalRunID)
            }
        case "turn.activity":
            if let actDict = payload["activity"] as? [String: Any],
               let actData = try? JSONSerialization.data(withJSONObject: actDict),
               let act = try? JSONDecoder().decode(AdeckDaemonToolActivity.self, from: actData) {
                streamingBuffer.upsertActivity(act, conversationID: convID, runID: externalRunID)
            }
        case "turn.usage":
            if let usageDict = payload["usage"] as? [String: Any],
               let usageData = try? JSONSerialization.data(withJSONObject: usageDict),
               let usage = try? JSONDecoder().decode(AdeckDaemonTokenUsage.self, from: usageData) {
                streamingBuffer.setUsage(usage, conversationID: convID, runID: externalRunID)
            }
        case "turn.reset":
            streamingBuffer.reset(conversationID: convID, runID: externalRunID)
        default:
            break
        }
    }

    func flashBanner(_ message: String) {
        actionBanner = message
        bannerClearTask?.cancel()
        bannerClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.actionBanner = nil
        }
    }

    func refreshDaemonChannels() {
        Task {
            await refreshDaemonChannelsAsync()
        }
    }

    @discardableResult
    func refreshDaemonChannelsAsync() async -> [AdeckDaemonChannel] {
        guard await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 3.0) else {
            daemonChannels = []
            return []
        }
        if let list = try? await client.fetchChannels() {
            daemonChannels = list
            return list
        }
        return daemonChannels
    }

    func deleteDaemonChannel(id: String) {
        Task {
            try? await client.deleteChannel(id: id)
            await refreshDaemonChannelsAsync()
        }
    }
}

#endif
