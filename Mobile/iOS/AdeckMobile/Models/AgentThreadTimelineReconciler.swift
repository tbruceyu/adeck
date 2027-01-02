import Foundation

/// Delivery lifecycle for an optimistically inserted user prompt before the
/// host transcript or live snapshot absorbs it.
enum OptimisticPromptDeliveryState: Equatable, Sendable {
    case sending
    case sent
    case terminalQueued
    case failed(String)

    var isPendingDelivery: Bool {
        switch self {
        case .sending, .sent, .terminalQueued:
            return true
        case .failed:
            return false
        }
    }

    var isDeliveredToHost: Bool {
        switch self {
        case .sent, .terminalQueued:
            return true
        case .sending, .failed:
            return false
        }
    }
}

/// Optimistically committed user message shown immediately on submit (frame 0)
/// before the remote transport or disk transcript echoes it back.
struct AgentOptimisticMobileMessage: Identifiable, Equatable, Sendable {
    let id: String
    let text: String
    let comparableText: String
    let attachmentCount: Int
    var deliveryState: OptimisticPromptDeliveryState
    let baselineCommittedTurnCount: Int
    let baselineLastCommittedTurnID: String?
    let baselineRenderedUserCount: Int
    let baselineLastRenderedUserID: String?
    let baselineLastRenderedUserComparableText: String?
    let createdAt: Date
}

/// Single canonical chronological entry rendered in a Codex-style thread view.
/// Both committed transcript detail (`RemoteAgentExecutionDetail`) and provisional
/// live hook snapshots (`RemoteAgent.conversationMessages`) project into this
/// single type so SwiftUI never tears down and swaps view trees mid-turn.
enum RenderedThreadEntryKind: Equatable, Sendable {
    case userPrompt(text: String)
    case optimisticUserPrompt(
        id: String,
        text: String,
        attachmentCount: Int,
        state: OptimisticPromptDeliveryState,
        canSteer: Bool
    )
    case assistantMessage(text: String, isLastInTurn: Bool, duration: Double?, isProvisional: Bool)
    case toolGroup(steps: [RemoteAgentToolStep], duration: Double?, isRunning: Bool)
    case changedFiles(diffs: [RemoteAgentCodeDiff])
    case taskChecklist(checklist: RemoteAgentSessionChecklist, isSessionRunning: Bool)
    case pendingReply
    case liveActivity(toolName: String, detail: String?)
}

struct RenderedThreadEntry: Identifiable, Equatable, Sendable {
    let id: String
    let turnID: String
    let kind: RenderedThreadEntryKind

    var byteLength: Int {
        switch kind {
        case .userPrompt(let text):
            return text.utf8.count
        case .optimisticUserPrompt(_, let text, _, _, _):
            return text.utf8.count
        case .assistantMessage(let text, _, _, _):
            return text.utf8.count
        case .toolGroup(let steps, _, _):
            return steps.reduce(0) { $0 + $1.id.utf8.count + ($1.output?.utf8.count ?? 0) }
        case .changedFiles(let diffs):
            return diffs.reduce(0) { $0 + $1.id.utf8.count + $1.additions + $1.deletions }
        case .taskChecklist(let checklist, let isRunning):
            return checklist.steps.reduce(0) {
                $0 + $1.title.utf8.count + $1.status.utf8.count
            } + (isRunning ? 1 : 0)
        case .pendingReply:
            return 0
        case .liveActivity(let tool, let detail):
            return tool.utf8.count + (detail?.utf8.count ?? 0)
        }
    }
}

/// Tracks an optimistic send waiting for the host to emit actual visible
/// assistant reply text so the reply-slot typing dots (`• • •`) never disappear
/// prematurely when the user prompt echoes back, during generic thinking, or
/// during the brief gap between `Stop` and `agents.detail` returning prose.
struct PendingReplyAwaiter: Equatable, Sendable {
    let optimisticID: String
    let baselineVisibleAssistantCount: Int
    let baselineLastAssistantID: String?
    let baselineLastAssistantTrimmedLength: Int
    let createdAt: Date
    var becameActiveAt: Date?
    var lastIdleObservedAt: Date?
}

/// Orca-inspired monotonic timeline reconciler that merges committed disk
/// transcript detail with live provisional hook snapshots without regressions,
/// out-of-order overwrites, or "X replaced by Y" prose swaps.
struct AgentThreadTimelineState: Equatable, Sendable {
    private static let nonConversationalBareCommands: Set<String> = [
        "/clear", "/new", "/reset", "/compact", "/model", "/effort", "/permissions",
        "/cost", "/status", "/help", "/exit", "/quit", "/resume",
        "/login", "/logout", "/mcp", "/doctor", "/init", "/config",
        "/memory", "/vim", "/bug", "/fast", "/rename",
    ]
    private static let conversationResetCommands: Set<String> = [
        "/clear", "/new", "/reset",
    ]
    static let staleSentExpirySeconds: TimeInterval = 30
    static let postStopReplyGraceSeconds: TimeInterval = 8

    /// Cached per-turn projected entries keyed by `turn.id` so 120ms/250ms ticks
    /// only re-project mutated turns while historical turns reuse COW-shared
    /// `RenderedThreadEntry` buffers (enabling O(1) Swift buffer-identity equality
    /// and avoiding repeated `trimmingCharacters` + `RemoteAgentCodeDiff.merged`).
    private struct CachedTurnProjection: Sendable {
        let signature: UInt64
        let isRunningLatest: Bool
        let entries: [RenderedThreadEntry]
    }

    private(set) var committedDetail: RemoteAgentExecutionDetail? {
        didSet {
            let nextFP = Self.detailDiffCacheFingerprint(committedDetail)
            if nextFP != lastDiffCacheFingerprint {
                lastDiffCacheFingerprint = nextFP
                rebuildDiffCaches()
            }
            if committedDetail?.session_id != oldValue?.session_id {
                projectedTurnCache.removeAll(keepingCapacity: true)
            }
        }
    }
    private var lastDiffCacheFingerprint: String = ""
    private var projectedTurnCache: [String: CachedTurnProjection] = [:]
    private(set) var sessionDiffLookup: RemoteAgentDiffLookup = .empty
    private(set) var turnChangedPathKeys: [String: Set<String>] = [:]
    private(set) var lastAcceptedRequestSeq: UInt64 = 0
    private(set) var optimisticMessages: [AgentOptimisticMobileMessage] = []
    private(set) var pendingReplyAwaiter: PendingReplyAwaiter?
    /// Monotonic revision bumped whenever `entries` mutates so view diffing
    /// and `UICollectionView` updates run in O(1) without deep array comparison.
    private(set) var entriesRevision: UInt64 = 1
    private(set) var entries: [RenderedThreadEntry] = [] {
        didSet {
            entriesRevision &+= 1
        }
    }

    /// Upper bound on accumulated paginated turns kept in RAM per session so
    /// scrolling far back and staying on a live streaming thread stays bounded.
    static let maxRetainedTurns = 160

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.lastAcceptedRequestSeq == rhs.lastAcceptedRequestSeq
            && lhs.optimisticMessages == rhs.optimisticMessages
            && lhs.pendingReplyAwaiter == rhs.pendingReplyAwaiter
            && lhs.entries == rhs.entries
            && lhs.committedDetail == rhs.committedDetail
    }

    init(initialDetail: RemoteAgentExecutionDetail? = nil, liveAgent: RemoteAgent? = nil, isDisconnected: Bool = false) {
        self.committedDetail = initialDetail
        self.lastDiffCacheFingerprint = Self.detailDiffCacheFingerprint(initialDetail)
        self.sessionDiffLookup = Self.buildDiffLookup(for: initialDetail)
        self.turnChangedPathKeys = Self.buildTurnChangedPathKeys(for: initialDetail)
        self.entries = Self.buildBaseEntriesWithCache(
            committedDetail: committedDetail,
            liveAgent: liveAgent,
            isDisconnected: isDisconnected,
            turnCache: &self.projectedTurnCache
        )
        if !optimisticMessages.isEmpty || pendingReplyAwaiter != nil || liveAgent != nil {
            self.entries = Self.appendOptimisticAndLiveActivity(
                to: self.entries,
                optimisticMessages: optimisticMessages,
                pendingReplyAwaiter: pendingReplyAwaiter,
                liveAgent: liveAgent,
                isDisconnected: isDisconnected
            )
        }
    }

    private static func detailDiffCacheFingerprint(_ detail: RemoteAgentExecutionDetail?) -> String {
        guard let detail, !detail.turns.isEmpty else { return "" }
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        let prime: UInt64 = 0x0000_0100_0000_01b3
        @inline(__always)
        func mix(_ str: String) {
            for b in str.utf8 { h ^= UInt64(b); h &*= prime }
            h ^= 0xFF; h &*= prime
        }
        mix(detail.session_id)
        if let wd = detail.working_directory { mix(wd) }
        var diffCount = 0
        for turn in detail.turns where !turn.diffs.isEmpty {
            mix(turn.id)
            for diff in turn.diffs {
                diffCount += 1
                mix(diff.id)
                mix(diff.file_path)
                h ^= UInt64(bitPattern: Int64(diff.additions)); h &*= prime
                h ^= UInt64(bitPattern: Int64(diff.deletions)); h &*= prime
                h ^= UInt64(diff.patch.utf8.count); h &*= prime
                if let first = diff.patch.utf8.first { h ^= UInt64(first); h &*= prime }
                if let last = diff.patch.utf8.last { h ^= UInt64(last); h &*= prime }
            }
        }
        return "\(diffCount):\(String(h, radix: 16))"
    }

    private static func turnProjectionSignature(_ turn: RemoteAgentTurn) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        let prime: UInt64 = 0x0000_0100_0000_01b3
        @inline(__always)
        func mixInt(_ v: Int) {
            h ^= UInt64(bitPattern: Int64(v)); h &*= prime
        }
        @inline(__always)
        func mixStr(_ s: String) {
            mixInt(s.utf8.count)
            for b in s.utf8 { h ^= UInt64(b); h &*= prime }
            h ^= 0xFF; h &*= prime
        }
        mixStr(turn.id)
        if let p = turn.prompt { mixStr(p) }
        if let dur = turn.duration {
            h ^= dur.bitPattern; h &*= prime
        }
        if let timeline = turn.timeline {
            mixInt(timeline.count)
            for block in timeline {
                mixStr(block.id)
                mixStr(block.kind)
                if let t = block.text { mixStr(t) }
                if let d = block.duration { h ^= d.bitPattern; h &*= prime }
                if block.is_running == true { mixInt(1) }
                if let tools = block.tools {
                    mixInt(tools.count)
                    for step in tools {
                        mixStr(step.id)
                        mixStr(step.status)
                        mixInt(step.input.utf8.count)
                        if let out = step.output { mixInt(out.utf8.count) }
                    }
                }
            }
        } else {
            mixInt(turn.responses.count)
            for r in turn.responses { mixStr(r) }
            mixInt(turn.tools.count)
            for step in turn.tools {
                mixStr(step.id)
                mixStr(step.status)
                mixInt(step.input.utf8.count)
                if let out = step.output { mixInt(out.utf8.count) }
            }
        }
        mixInt(turn.diffs.count)
        for diff in turn.diffs {
            mixStr(diff.id)
            mixStr(diff.file_path)
            mixInt(diff.additions)
            mixInt(diff.deletions)
            mixInt(diff.patch.utf8.count)
        }
        return h
    }

    func changedPathKeys(forTurnID turnID: String) -> Set<String> {
        turnChangedPathKeys[turnID] ?? []
    }

    private mutating func rebuildDiffCaches() {
        sessionDiffLookup = Self.buildDiffLookup(for: committedDetail)
        turnChangedPathKeys = Self.buildTurnChangedPathKeys(for: committedDetail)
    }

    private static func buildDiffLookup(for detail: RemoteAgentExecutionDetail?) -> RemoteAgentDiffLookup {
        guard let detail, !detail.turns.isEmpty else { return .empty }
        return RemoteAgentDiffLookup.build(
            turns: detail.turns,
            workingDirectory: detail.working_directory
        )
    }

    private static func buildTurnChangedPathKeys(for detail: RemoteAgentExecutionDetail?) -> [String: Set<String>] {
        guard let detail, !detail.turns.isEmpty else { return [:] }
        let normalizedWD: String? = {
            guard let wd = detail.working_directory?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !wd.isEmpty else { return nil }
            let std = (wd as NSString).standardizingPath
            return std.hasSuffix("/") ? std : std + "/"
        }()
        var map: [String: Set<String>] = [:]
        for turn in detail.turns where !turn.diffs.isEmpty {
            var keys: Set<String> = []
            for diff in turn.diffs {
                let key = RemoteAgentCodeDiff.normalizedPathKey(for: diff.file_path)
                keys.insert(key)
                if let normalizedWD {
                    if key.hasPrefix(normalizedWD) {
                        keys.insert(String(key.dropFirst(normalizedWD.count)))
                    } else if !key.hasPrefix("/") {
                        keys.insert(RemoteAgentCodeDiff.normalizedPathKey(for: normalizedWD + key))
                    }
                }
            }
            map[turn.id] = keys
        }
        return map
    }

    var workingDirectory: String? {
        committedDetail?.working_directory
    }

    var tokenUsage: RemoteAgentTokenUsage? {
        committedDetail?.token_usage
    }

    var nextBeforeTurnIndex: Int? {
        guard let detail = committedDetail else { return nil }
        let start = Self.effectiveStartTurnIndex(for: detail)
        return start > 0 ? start : nil
    }

    var hasEarlierTurns: Bool {
        guard let detail = committedDetail else { return false }
        if let explicit = detail.has_more {
            return explicit && (nextBeforeTurnIndex ?? 0) > 0
        }
        return (nextBeforeTurnIndex ?? 0) > 0
    }

    var remainingEarlierTurnCount: Int {
        nextBeforeTurnIndex ?? 0
    }

    var totalDiffSummary: (files: Int, additions: Int, deletions: Int) {
        guard let turns = committedDetail?.turns, !turns.isEmpty else { return (0, 0, 0) }
        var seenPaths: [String: (Int, Int)] = [:]
        for turn in turns {
            for diff in turn.diffs {
                let current = seenPaths[diff.file_path] ?? (0, 0)
                seenPaths[diff.file_path] = (current.0 + diff.additions, current.1 + diff.deletions)
            }
        }
        let additions = seenPaths.values.reduce(0) { $0 + $1.0 }
        let deletions = seenPaths.values.reduce(0) { $0 + $1.1 }
        return (seenPaths.count, additions, deletions)
    }

    var scrollFingerprint: String {
        let last = entries.last
        return "\(entries.count):\(last?.id ?? ""):\(last?.byteLength ?? 0)"
    }

    /// Returns `true` when submitting `text` (with optional attachments) should
    /// append an immediate optimistic user message bubble. Bare CLI control
    /// commands (`/model`, `/compact`, `/clear`, `/rename`, etc.) operate on
    /// the TUI without adding a conversation turn.
    static func shouldCreateOptimisticMessage(
        text: String,
        attachmentCount: Int
    ) -> Bool {
        if attachmentCount > 0 { return true }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("/") {
            let firstToken = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace).first.map(String.init) ?? trimmed
            let lower = firstToken.lowercased()
            if !trimmed.contains(where: \.isWhitespace) && nonConversationalBareCommands.contains(lower) {
                return false
            }
            if lower == "/rename" || lower == "/model" || lower == "/effort" || lower == "/permissions" {
                return false
            }
        }
        return true
    }

    static func isConversationResetCommand(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"),
              !trimmed.contains(where: \.isWhitespace) else {
            return false
        }
        return conversationResetCommands.contains(trimmed.lowercased())
    }

    /// Detects an in-place conversation clear or switch (e.g. `/clear`, `/new`,
    /// `/resume`) on the same live terminal surface `session_id` without falsely
    /// firing on initial `nil -> realID` binding or Antigravity sibling
    /// `transcript.jsonl` <-> `transcript_full.jsonl` upgrades.
    static func didSwitchConversation(
        from previous: RemoteAgent?,
        to next: RemoteAgent
    ) -> Bool {
        guard let previous,
              previous.device_id == next.device_id,
              previous.session_id == next.session_id else {
            return false
        }
        if next.effectiveConversationGeneration > previous.effectiveConversationGeneration {
            return true
        }
        if next.isConversationCleared && !previous.isConversationCleared {
            return true
        }
        if let prevID = previous.resumableSessionID,
           let nextID = next.resumableSessionID {
            return prevID != nextID
        }
        if let prevPath = normalizedTranscriptIdentityPath(previous.transcript_path),
           let nextPath = normalizedTranscriptIdentityPath(next.transcript_path),
           prevPath != nextPath {
            return true
        }
        return false
    }

    private static func normalizedTranscriptIdentityPath(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let standardized = (trimmed as NSString).standardizingPath
        let fileName = (standardized as NSString).lastPathComponent
        if fileName == "transcript.jsonl" || fileName == "transcript_full.jsonl" {
            return (standardized as NSString).deletingLastPathComponent
        }
        return standardized
    }

    /// Resets the monotonic timeline cleanly after an explicit `/clear` or
    /// in-place conversation switch so the monotonic `shouldAccept` guard never
    /// blocks an empty or fewer-turn new conversation on the same surface ID.
    mutating func resetForConversationClear(
        liveAgent: RemoteAgent?,
        isDisconnected: Bool
    ) {
        committedDetail = nil
        lastAcceptedRequestSeq = 0
        optimisticMessages = []
        pendingReplyAwaiter = nil
        entries = Self.buildEntries(
            committedDetail: nil,
            liveAgent: liveAgent,
            optimisticMessages: [],
            pendingReplyAwaiter: nil,
            isDisconnected: isDisconnected
        )
    }

    static func normalizeComparablePrompt(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Immediately appends an optimistic user message on frame 0 when the user
    /// submits input, returning its stable optimistic ID (or `nil` for bare TUI
    /// control commands).
    @discardableResult
    mutating func appendOptimisticMessage(
        id: String = "optimistic::\(UUID().uuidString)",
        text: String,
        attachmentCount: Int = 0,
        liveAgent: RemoteAgent?,
        isDisconnected: Bool,
        now: Date = Date()
    ) -> String? {
        guard Self.shouldCreateOptimisticMessage(text: text, attachmentCount: attachmentCount) else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseUserPrompts: [(id: String, comparable: String)] = entries.compactMap { entry in
            guard case .userPrompt(let promptText) = entry.kind else { return nil }
            return (entry.id, Self.normalizeComparablePrompt(promptText))
        }
        let visibleAssistants = Self.visibleAssistantSnapshots(in: entries)
        let item = AgentOptimisticMobileMessage(
            id: id,
            text: trimmed,
            comparableText: Self.normalizeComparablePrompt(trimmed),
            attachmentCount: attachmentCount,
            deliveryState: .sending,
            baselineCommittedTurnCount: committedDetail?.turns.count ?? 0,
            baselineLastCommittedTurnID: committedDetail?.turns.last?.id,
            baselineRenderedUserCount: baseUserPrompts.count,
            baselineLastRenderedUserID: baseUserPrompts.last?.id,
            baselineLastRenderedUserComparableText: baseUserPrompts.last?.comparable,
            createdAt: now
        )
        optimisticMessages.append(item)
        pendingReplyAwaiter = PendingReplyAwaiter(
            optimisticID: id,
            baselineVisibleAssistantCount: visibleAssistants.count,
            baselineLastAssistantID: visibleAssistants.last?.id,
            baselineLastAssistantTrimmedLength: visibleAssistants.last?.trimmedLength ?? 0,
            createdAt: now,
            becameActiveAt: nil,
            lastIdleObservedAt: nil
        )
        entries = Self.buildEntries(
            committedDetail: committedDetail,
            liveAgent: liveAgent,
            optimisticMessages: optimisticMessages,
            pendingReplyAwaiter: pendingReplyAwaiter,
            isDisconnected: isDisconnected
        )
        return id
    }

    mutating func markOptimisticMessageSending(
        id: String,
        liveAgent: RemoteAgent?,
        isDisconnected: Bool,
        now: Date = Date()
    ) {
        guard let idx = optimisticMessages.firstIndex(where: { $0.id == id }) else { return }
        optimisticMessages[idx].deliveryState = .sending
        if pendingReplyAwaiter == nil {
            let visibleAssistants = Self.visibleAssistantSnapshots(in: entries)
            pendingReplyAwaiter = PendingReplyAwaiter(
                optimisticID: id,
                baselineVisibleAssistantCount: visibleAssistants.count,
                baselineLastAssistantID: visibleAssistants.last?.id,
                baselineLastAssistantTrimmedLength: visibleAssistants.last?.trimmedLength ?? 0,
                createdAt: now,
                becameActiveAt: nil,
                lastIdleObservedAt: nil
            )
        }
        entries = Self.buildEntries(
            committedDetail: committedDetail,
            liveAgent: liveAgent,
            optimisticMessages: optimisticMessages,
            pendingReplyAwaiter: pendingReplyAwaiter,
            isDisconnected: isDisconnected
        )
    }

    mutating func markOptimisticMessageSent(
        id: String,
        liveAgent: RemoteAgent?,
        isDisconnected: Bool
    ) {
        guard let idx = optimisticMessages.firstIndex(where: { $0.id == id }) else { return }
        optimisticMessages[idx].deliveryState = .sent
        entries = Self.buildEntries(
            committedDetail: committedDetail,
            liveAgent: liveAgent,
            optimisticMessages: optimisticMessages,
            pendingReplyAwaiter: pendingReplyAwaiter,
            isDisconnected: isDisconnected
        )
    }

    mutating func markOptimisticMessageTerminalQueued(
        id: String,
        liveAgent: RemoteAgent?,
        isDisconnected: Bool
    ) {
        guard let idx = optimisticMessages.firstIndex(where: { $0.id == id }) else { return }
        optimisticMessages[idx].deliveryState = .terminalQueued
        entries = Self.buildEntries(
            committedDetail: committedDetail,
            liveAgent: liveAgent,
            optimisticMessages: optimisticMessages,
            pendingReplyAwaiter: pendingReplyAwaiter,
            isDisconnected: isDisconnected
        )
    }

    mutating func markTerminalQueuedMessagesSteered(
        liveAgent: RemoteAgent?,
        isDisconnected: Bool
    ) {
        var changed = false
        for idx in optimisticMessages.indices where optimisticMessages[idx].deliveryState == .terminalQueued {
            optimisticMessages[idx].deliveryState = .sent
            changed = true
        }
        guard changed else { return }
        entries = Self.buildEntries(
            committedDetail: committedDetail,
            liveAgent: liveAgent,
            optimisticMessages: optimisticMessages,
            pendingReplyAwaiter: pendingReplyAwaiter,
            isDisconnected: isDisconnected
        )
    }

    mutating func markOptimisticMessageFailed(
        id: String,
        error: String,
        liveAgent: RemoteAgent?,
        isDisconnected: Bool
    ) {
        guard let idx = optimisticMessages.firstIndex(where: { $0.id == id }) else { return }
        optimisticMessages[idx].deliveryState = .failed(error)
        if pendingReplyAwaiter?.optimisticID == id,
           !optimisticMessages.contains(where: { $0.deliveryState.isPendingDelivery }) {
            pendingReplyAwaiter = nil
        }
        entries = Self.buildEntries(
            committedDetail: committedDetail,
            liveAgent: liveAgent,
            optimisticMessages: optimisticMessages,
            pendingReplyAwaiter: pendingReplyAwaiter,
            isDisconnected: isDisconnected
        )
    }

    mutating func removeOptimisticMessage(
        id: String,
        liveAgent: RemoteAgent?,
        isDisconnected: Bool
    ) {
        let before = optimisticMessages.count
        optimisticMessages.removeAll { $0.id == id }
        guard optimisticMessages.count != before else { return }
        if pendingReplyAwaiter?.optimisticID == id,
           !optimisticMessages.contains(where: { $0.deliveryState.isPendingDelivery }) {
            pendingReplyAwaiter = nil
        }
        entries = Self.buildEntries(
            committedDetail: committedDetail,
            liveAgent: liveAgent,
            optimisticMessages: optimisticMessages,
            pendingReplyAwaiter: pendingReplyAwaiter,
            isDisconnected: isDisconnected
        )
    }

    /// Prepends an earlier paginated page of turns (`before_turn_index`) onto the
    /// currently loaded transcript without dropping newer turns or live state.
    @discardableResult
    mutating func prependOlderDetail(
        _ olderDetail: RemoteAgentExecutionDetail,
        liveAgent: RemoteAgent?,
        isDisconnected: Bool,
        now: Date = Date()
    ) -> Bool {
        guard let current = committedDetail,
              olderDetail.session_id == current.session_id else {
            return reconcile(
                liveAgent: liveAgent,
                incomingDetail: olderDetail,
                isDisconnected: isDisconnected,
                now: now
            )
        }
        let existingIDs = Set(current.turns.map(\.id))
        let newPrefix = olderDetail.turns.filter { !existingIDs.contains($0.id) }
        let combinedTurns = newPrefix + current.turns
        let currentStart = Self.effectiveStartTurnIndex(for: current)
        let olderStart = Self.effectiveStartTurnIndex(for: olderDetail)
        let nextStart = min(currentStart, olderStart)
        let nextTotal = max(current.total_turns, olderDetail.total_turns, combinedTurns.count)
        let nextHasMore = nextStart > 0

        committedDetail = RemoteAgentExecutionDetail(
            session_id: current.session_id,
            working_directory: current.working_directory ?? olderDetail.working_directory,
            total_turns: nextTotal,
            turns: combinedTurns,
            token_usage: current.token_usage ?? olderDetail.token_usage,
            checklist: current.checklist ?? olderDetail.checklist,
            snapshot_revision: current.snapshot_revision ?? olderDetail.snapshot_revision,
            content_signature: current.content_signature ?? olderDetail.content_signature,
            start_turn_index: nextStart,
            has_more: nextHasMore
        )
        return reconcile(
            liveAgent: liveAgent,
            incomingDetail: nil,
            isDisconnected: isDisconnected,
            now: now
        )
    }

    /// Carries over already-rendered historical turns and any in-flight optimistic
    /// user messages when a saved historical session is auto-resumed under a fresh
    /// live session ID, preventing history wipeouts or blank-state flashes while
    /// the remote CLI boots and binds its transcript.
    func carriedOverForResume(
        newSessionID: String,
        liveAgent: RemoteAgent,
        now: Date = Date()
    ) -> AgentThreadTimelineState {
        var next = self
        if let current = next.committedDetail {
            next.committedDetail = RemoteAgentExecutionDetail(
                session_id: newSessionID,
                working_directory: current.working_directory,
                total_turns: current.total_turns,
                turns: current.turns,
                token_usage: current.token_usage,
                checklist: current.checklist,
                snapshot_revision: nil,
                content_signature: nil,
                start_turn_index: current.start_turn_index,
                has_more: current.has_more
            )
        }
        next.lastAcceptedRequestSeq = 0
        next.reconcile(
            liveAgent: liveAgent,
            incomingDetail: nil,
            isDisconnected: false,
            now: now
        )
        return next
    }

    /// Reconciles an incoming detail response (with monotonic request sequence guard)
    /// and/or updated live agent snapshot into a stable chronological timeline.
    @discardableResult
    mutating func reconcile(
        liveAgent: RemoteAgent?,
        incomingDetail: RemoteAgentExecutionDetail? = nil,
        requestSeq: UInt64? = nil,
        isDisconnected: Bool,
        now: Date = Date()
    ) -> Bool {
        if let incomingDetail {
            let seqAllowed = requestSeq.map { $0 >= lastAcceptedRequestSeq } ?? true
            let stitched = Self.mergePreservingEarlierTurns(incoming: incomingDetail, over: committedDetail)
            if seqAllowed, Self.shouldAccept(incoming: stitched, over: committedDetail) {
                if let requestSeq {
                    lastAcceptedRequestSeq = requestSeq
                }
                committedDetail = stitched
            }
        }

        let baseEntries = Self.buildBaseEntriesWithCache(
            committedDetail: committedDetail,
            liveAgent: liveAgent,
            isDisconnected: isDisconnected,
            turnCache: &projectedTurnCache
        )
        if !optimisticMessages.isEmpty {
            optimisticMessages = Self.reconcileOptimisticMessages(
                optimisticMessages,
                againstBaseEntries: baseEntries,
                committedDetail: committedDetail,
                isAgentActive: ((liveAgent?.status.isActive == true) || (liveAgent?.hasPendingLaunch == true))
                    && !isDisconnected,
                now: now
            )
        }
        if let awaiter = pendingReplyAwaiter {
            pendingReplyAwaiter = Self.reconcilePendingReplyAwaiter(
                awaiter,
                againstBaseEntries: baseEntries,
                optimisticMessages: optimisticMessages,
                liveAgent: liveAgent,
                isDisconnected: isDisconnected,
                now: now
            )
        }
        let nextEntries = Self.appendOptimisticAndLiveActivity(
            to: baseEntries,
            optimisticMessages: optimisticMessages,
            pendingReplyAwaiter: pendingReplyAwaiter,
            liveAgent: liveAgent,
            isDisconnected: isDisconnected
        )
        guard nextEntries != entries else { return false }
        entries = nextEntries
        return true
    }

    private static func effectiveStartTurnIndex(for detail: RemoteAgentExecutionDetail) -> Int {
        if let explicit = detail.start_turn_index {
            return max(0, explicit)
        }
        return max(0, detail.total_turns - detail.turns.count)
    }

    /// Preserves already-loaded earlier history pages when a live tail refresh
    /// arrives with only the latest window (`incomingStart > currentStart`).
    private static func mergePreservingEarlierTurns(
        incoming: RemoteAgentExecutionDetail,
        over current: RemoteAgentExecutionDetail?
    ) -> RemoteAgentExecutionDetail {
        guard let current,
              incoming.session_id == current.session_id,
              !current.turns.isEmpty,
              !incoming.turns.isEmpty else {
            return incoming
        }
        let curStart = effectiveStartTurnIndex(for: current)
        let inStart = effectiveStartTurnIndex(for: incoming)
        guard curStart < inStart else {
            return incoming
        }
        let incomingIDs = Set(incoming.turns.map(\.id))
        let prefixCount: Int = current.turns.firstIndex(where: { incomingIDs.contains($0.id) })
            ?? min(current.turns.count, inStart - curStart)
        let earlierPrefix = current.turns.prefix(prefixCount).filter { !incomingIDs.contains($0.id) }
        guard !earlierPrefix.isEmpty else {
            return incoming
        }
        var combined = Array(earlierPrefix) + incoming.turns
        var resolvedStart = curStart
        if combined.count > Self.maxRetainedTurns {
            let dropped = combined.count - Self.maxRetainedTurns
            combined = Array(combined.dropFirst(dropped))
            resolvedStart += dropped
        }
        return RemoteAgentExecutionDetail(
            session_id: incoming.session_id,
            working_directory: incoming.working_directory ?? current.working_directory,
            total_turns: max(incoming.total_turns, combined.count),
            turns: combined,
            token_usage: incoming.token_usage ?? current.token_usage,
            checklist: incoming.checklist ?? current.checklist,
            snapshot_revision: incoming.snapshot_revision ?? current.snapshot_revision,
            content_signature: incoming.content_signature ?? current.content_signature,
            start_turn_index: resolvedStart,
            has_more: resolvedStart > 0
        )
    }

    /// Monotonic acceptance predicate: prevents stale cached or lagging disk JSONL
    /// responses from overwriting newer already-rendered transcript turns.
    static func shouldAccept(
        incoming: RemoteAgentExecutionDetail,
        over current: RemoteAgentExecutionDetail?
    ) -> Bool {
        guard let current else { return true }
        if incoming.session_id != current.session_id {
            return true
        }
        if incoming.turns.isEmpty && !current.turns.isEmpty {
            return false
        }
        if let inRev = incoming.snapshot_revision,
           let curRev = current.snapshot_revision,
           inRev < curRev {
            return false
        }
        if incoming.total_turns < current.total_turns {
            return false
        }
        if incoming.turns.count < current.turns.count && incoming.total_turns == current.total_turns {
            return false
        }
        if incoming.turns.count == current.turns.count,
           let inLast = incoming.turns.last,
           let curLast = current.turns.last,
           inLast.id == curLast.id {
            let inLastScore = turnCompletenessScore(inLast)
            let curLastScore = turnCompletenessScore(curLast)
            let inEarlierScore = incoming.turns.dropLast().reduce(0) { $0 + turnCompletenessScore($1) }
            let curEarlierScore = current.turns.dropLast().reduce(0) { $0 + turnCompletenessScore($1) }
            // Allow an incoming detail to replace a cached snapshot when an earlier
            // turn gained newly flushed disk content (for example Turn 1's reply
            // landing after a provisional tail had already started Turn 2).
            if inEarlierScore <= curEarlierScore && inLastScore < curLastScore {
                return false
            }
        }
        return true
    }

    private static func turnCompletenessScore(_ turn: RemoteAgentTurn) -> Int {
        let timelineText = (turn.timeline ?? []).reduce(0) { sum, block in
            sum + (block.text?.utf8.count ?? 0) + (block.tools?.count ?? 0) * 64
        }
        let responsesText = turn.responses.reduce(0) { $0 + $1.utf8.count }
        let toolsScore = turn.tools.reduce(0) { sum, tool in
            sum + 64 + (tool.output?.utf8.count ?? 0) + (tool.status == "running" ? 0 : 16)
        }
        let diffsScore = turn.diffs.count * 64
        let checklistScore = (turn.checklist?.steps.count ?? 0) * 32
            + (turn.checklist?.completedCount ?? 0) * 16
        return max(timelineText, responsesText + toolsScore) + diffsScore + checklistScore
    }

    static func buildEntries(
        committedDetail: RemoteAgentExecutionDetail?,
        liveAgent: RemoteAgent?,
        optimisticMessages: [AgentOptimisticMobileMessage] = [],
        pendingReplyAwaiter: PendingReplyAwaiter? = nil,
        isDisconnected: Bool
    ) -> [RenderedThreadEntry] {
        let base = buildBaseEntries(
            committedDetail: committedDetail,
            liveAgent: liveAgent,
            isDisconnected: isDisconnected
        )
        return appendOptimisticAndLiveActivity(
            to: base,
            optimisticMessages: optimisticMessages,
            pendingReplyAwaiter: pendingReplyAwaiter,
            liveAgent: liveAgent,
            isDisconnected: isDisconnected
        )
    }

    private static func buildBaseEntries(
        committedDetail: RemoteAgentExecutionDetail?,
        liveAgent: RemoteAgent?,
        isDisconnected: Bool
    ) -> [RenderedThreadEntry] {
        var ephemeralCache: [String: CachedTurnProjection] = [:]
        return buildBaseEntriesWithCache(
            committedDetail: committedDetail,
            liveAgent: liveAgent,
            isDisconnected: isDisconnected,
            turnCache: &ephemeralCache
        )
    }

    private static func buildBaseEntriesWithCache(
        committedDetail: RemoteAgentExecutionDetail?,
        liveAgent: RemoteAgent?,
        isDisconnected: Bool,
        turnCache: inout [String: CachedTurnProjection]
    ) -> [RenderedThreadEntry] {
        var result: [RenderedThreadEntry] = []
        let isAgentRunning = (liveAgent?.status.isActive == true) && !isDisconnected
        let checklist = committedDetail?.checklist.flatMap { $0.steps.isEmpty ? nil : $0 }

        if let detail = committedDetail, !detail.turns.isEmpty {
            result.reserveCapacity(detail.turns.count * 3 + 4)
            let explicitTurnID = checklist?.turn_id?.trimmingCharacters(in: .whitespacesAndNewlines)
            let matchedCommittedTurnID: String? = {
                guard let explicitTurnID, !explicitTurnID.isEmpty else { return nil }
                return detail.turns.contains(where: { $0.id == explicitTurnID }) ? explicitTurnID : nil
            }()

            var emittedSessionChecklist = false
            for (turnIndex, turn) in detail.turns.enumerated() {
                let isLatestTurn = turnIndex == detail.turns.count - 1
                let isRunningLatest = isLatestTurn && isAgentRunning
                let sig = turnProjectionSignature(turn)
                if let cached = turnCache[turn.id],
                   cached.signature == sig,
                   cached.isRunningLatest == isRunningLatest {
                    result.append(contentsOf: cached.entries)
                } else {
                    var turnEntries: [RenderedThreadEntry] = []
                    turnEntries.reserveCapacity(4)
                    appendCommittedTurn(
                        turn,
                        isRunningLatest: isRunningLatest,
                        into: &turnEntries
                    )
                    turnCache[turn.id] = CachedTurnProjection(
                        signature: sig,
                        isRunningLatest: isRunningLatest,
                        entries: turnEntries
                    )
                    result.append(contentsOf: turnEntries)
                }
                let turnChecklist: RemoteAgentSessionChecklist? = {
                    if let owned = turn.checklist, !owned.steps.isEmpty {
                        if matchedCommittedTurnID == turn.id {
                            emittedSessionChecklist = true
                        }
                        return owned
                    }
                    if let checklist, matchedCommittedTurnID == turn.id {
                        emittedSessionChecklist = true
                        return checklist
                    }
                    return nil
                }()
                if let turnChecklist {
                    result.append(RenderedThreadEntry(
                        id: "\(turn.id):checklist",
                        turnID: turn.id,
                        kind: .taskChecklist(
                            checklist: turnChecklist,
                            isSessionRunning: isLatestTurn && isAgentRunning
                        )
                    ))
                }
            }
            if turnCache.count > detail.turns.count + 32 {
                let liveIDs = Set(detail.turns.map(\.id))
                turnCache = turnCache.filter { liveIDs.contains($0.key) }
            }
            if let liveAgent {
                appendProvisionalTail(
                    from: liveAgent,
                    committedTurns: detail.turns,
                    into: &result
                )
            }
            // When the session-level checklist has no explicit turn_id (legacy
            // host or turnless provisional snapshot), attach it once inline at
            // the end of the latest turn without ever pinning above the composer.
            if let checklist,
               !emittedSessionChecklist,
               (explicitTurnID == nil || explicitTurnID?.isEmpty == true) {
                let anchorTurnID = result.last?.turnID ?? detail.turns.last?.id ?? "__checklist__"
                result.append(RenderedThreadEntry(
                    id: "\(anchorTurnID):checklist",
                    turnID: anchorTurnID,
                    kind: .taskChecklist(
                        checklist: checklist,
                        isSessionRunning: isAgentRunning
                    )
                ))
            }
        } else if let liveAgent {
            appendLiveSnapshotMessages(liveAgent.conversationMessages, into: &result)
            if let checklist {
                let anchorTurnID = result.last?.turnID ?? "__checklist__"
                result.append(RenderedThreadEntry(
                    id: "\(anchorTurnID):checklist",
                    turnID: anchorTurnID,
                    kind: .taskChecklist(
                        checklist: checklist,
                        isSessionRunning: isAgentRunning
                    )
                ))
            }
        }
        return result
    }

    private static func appendOptimisticAndLiveActivity(
        to baseEntries: [RenderedThreadEntry],
        optimisticMessages: [AgentOptimisticMobileMessage],
        pendingReplyAwaiter: PendingReplyAwaiter?,
        liveAgent: RemoteAgent?,
        isDisconnected: Bool
    ) -> [RenderedThreadEntry] {
        var result = baseEntries
        let isAgentRunning = (liveAgent?.status.isActive == true) && !isDisconnected
        let canPromoteQueued = isAgentRunning && (liveAgent?.supportsTerminalQueuePromoteEffective == true)
        for optimistic in optimisticMessages {
            result.append(RenderedThreadEntry(
                id: optimistic.id,
                turnID: optimistic.id,
                kind: .optimisticUserPrompt(
                    id: optimistic.id,
                    text: optimistic.text,
                    attachmentCount: optimistic.attachmentCount,
                    state: optimistic.deliveryState,
                    canSteer: optimistic.deliveryState == .terminalQueued && canPromoteQueued
                )
            ))
        }

        let hasPendingOptimisticReply = !isDisconnected && optimisticMessages.contains {
            $0.deliveryState.isPendingDelivery
        }
        let awaitingVisibleReplyText = !isDisconnected && (pendingReplyAwaiter != nil || hasPendingOptimisticReply)
        let hasTrailingRunningTool: Bool = {
            guard let last = result.last else { return false }
            if case .toolGroup(_, _, let running) = last.kind { return running }
            return false
        }()
        let namedTool = liveAgent?.current_tool?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNamedTool = !(namedTool?.isEmpty ?? true)

        // Keep the mocked reply typing dots (`• • •`) visible continuously from
        // frame 0 of submit until actual visible reply text (or concrete tool
        // progress) appears — never dropping or swapping to a generic "Thinking…"
        // spinner during prompt absorption, initial thinking, or the brief gap
        // between Stop and `agents.detail` returning the assistant prose.
        if awaitingVisibleReplyText {
            if isAgentRunning && hasTrailingRunningTool {
                // Active inline tool group already displays visible progress.
            } else if isAgentRunning, hasNamedTool, let namedTool {
                result.append(RenderedThreadEntry(
                    id: "__live_activity__",
                    turnID: result.last?.turnID ?? "__live__",
                    kind: .liveActivity(
                        toolName: namedTool,
                        detail: liveAgent?.tool_description
                    )
                ))
            } else {
                result.append(RenderedThreadEntry(
                    id: "__live_activity__",
                    turnID: result.last?.turnID ?? "__live__",
                    kind: .pendingReply
                ))
            }
        } else if let liveAgent, isAgentRunning, !hasTrailingRunningTool {
            result.append(RenderedThreadEntry(
                id: "__live_activity__",
                turnID: result.last?.turnID ?? "__live__",
                kind: .liveActivity(
                    toolName: hasNamedTool ? namedTool! : String(localized: "Thinking…"),
                    detail: liveAgent.tool_description
                )
            ))
        }

        return result
    }

    private static func visibleAssistantSnapshots(
        in entries: [RenderedThreadEntry]
    ) -> [(id: String, trimmedLength: Int)] {
        entries.compactMap { entry in
            guard case .assistantMessage(let text, _, _, _) = entry.kind else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return (entry.id, trimmed.count)
        }
    }

    private static func reconcilePendingReplyAwaiter(
        _ awaiter: PendingReplyAwaiter,
        againstBaseEntries baseEntries: [RenderedThreadEntry],
        optimisticMessages: [AgentOptimisticMobileMessage],
        liveAgent: RemoteAgent?,
        isDisconnected: Bool,
        now: Date
    ) -> PendingReplyAwaiter? {
        guard !isDisconnected else { return awaiter }

        // Clear immediately once actual visible reply text has arrived beyond
        // the pre-send baseline so `• • •` disappears on the exact frame text appears.
        // Anchor on `baselineLastAssistantID` so prepending earlier history turns
        // (e.g. `maxTurns: 5 -> 8` or `loadOlderTurns`) never falsely clears the awaiter.
        let visibleAssistants = visibleAssistantSnapshots(in: baseEntries)
        let hasNewVisibleReplyText: Bool = {
            if let anchorID = awaiter.baselineLastAssistantID,
               let anchorIdx = visibleAssistants.lastIndex(where: { $0.id == anchorID }) {
                if anchorIdx < visibleAssistants.count - 1 {
                    return true
                }
                return visibleAssistants[anchorIdx].trimmedLength > awaiter.baselineLastAssistantTrimmedLength
            }
            if awaiter.baselineVisibleAssistantCount == 0 {
                return !visibleAssistants.isEmpty
            }
            if let last = visibleAssistants.last {
                if last.id != awaiter.baselineLastAssistantID {
                    return true
                }
                if last.trimmedLength > awaiter.baselineLastAssistantTrimmedLength {
                    return true
                }
            }
            return false
        }()
        if hasNewVisibleReplyText {
            return nil
        }

        if liveAgent?.interrupted == true {
            return nil
        }

        var updated = awaiter
        let isAgentActive = (liveAgent?.status.isActive == true) || (liveAgent?.hasPendingLaunch == true)
        if isAgentActive {
            if updated.becameActiveAt == nil {
                updated.becameActiveAt = now
            }
            updated.lastIdleObservedAt = nil
            return updated
        }

        let hasActiveOptimistic = optimisticMessages.contains {
            $0.deliveryState.isPendingDelivery
        }
        if hasActiveOptimistic {
            return updated
        }

        // If the turn ran and settled idle without prose yet, keep `• • •`
        // across the brief post-Stop detail fetch grace window, then clear.
        if updated.becameActiveAt != nil {
            let idleSince = updated.lastIdleObservedAt ?? now
            updated.lastIdleObservedAt = idleSince
            if now.timeIntervalSince(idleSince) >= postStopReplyGraceSeconds {
                return nil
            }
            return updated
        }

        if now.timeIntervalSince(updated.createdAt) >= staleSentExpirySeconds {
            return nil
        }
        return updated
    }

    private static func reconcileOptimisticMessages(
        _ pending: [AgentOptimisticMobileMessage],
        againstBaseEntries baseEntries: [RenderedThreadEntry],
        committedDetail: RemoteAgentExecutionDetail?,
        isAgentActive: Bool,
        now: Date
    ) -> [AgentOptimisticMobileMessage] {
        guard !pending.isEmpty else { return [] }
        let renderedUsers: [(id: String, comparable: String)] = baseEntries.compactMap { entry in
            guard case .userPrompt(let text) = entry.kind else { return nil }
            return (entry.id, normalizeComparablePrompt(text))
        }
        let committedTurns = committedDetail?.turns ?? []
        var claimedIndices = Set<Int>()
        var remaining: [AgentOptimisticMobileMessage] = []
        remaining.reserveCapacity(pending.count)

        for item in pending {
            // Anchor candidate matching strictly AFTER the last rendered user prompt
            // that existed when this message was submitted. Prepending earlier turns
            // (e.g. initial `maxTurns: 5` expanding to `8` on post-send refresh, or
            // loading older history pages) shifts indices right without appending any
            // new tail turns — anchored slicing ensures earlier turns never falsely
            // absorb an in-flight or queued steered prompt.
            let anchorIdx: Int? = {
                if let baselineID = item.baselineLastRenderedUserID,
                   let idx = renderedUsers.lastIndex(where: { $0.id == baselineID }) {
                    return idx
                }
                if let baselineText = item.baselineLastRenderedUserComparableText,
                   !baselineText.isEmpty,
                   let idx = renderedUsers.lastIndex(where: { $0.comparable == baselineText }) {
                    return idx
                }
                return nil
            }()

            var candidateIndices: [Int] = []
            if let anchorIdx {
                if anchorIdx + 1 < renderedUsers.count {
                    for idx in (anchorIdx + 1)..<renderedUsers.count where !claimedIndices.contains(idx) {
                        candidateIndices.append(idx)
                    }
                }
            } else if item.baselineRenderedUserCount == 0 {
                for idx in 0..<renderedUsers.count where !claimedIndices.contains(idx) {
                    candidateIndices.append(idx)
                }
            } else if renderedUsers.count > item.baselineRenderedUserCount {
                for idx in item.baselineRenderedUserCount..<renderedUsers.count where !claimedIndices.contains(idx) {
                    candidateIndices.append(idx)
                }
            } else if let lastIdx = renderedUsers.indices.last,
                      !claimedIndices.contains(lastIdx),
                      (renderedUsers[lastIdx].id != item.baselineLastRenderedUserID
                       || committedTurns.last?.id != item.baselineLastCommittedTurnID) {
                candidateIndices.append(lastIdx)
            }

            // Pass 1: exact / substring match on normalized prompt text beyond baseline.
            if !item.comparableText.isEmpty,
               let matchedIdx = candidateIndices.first(where: { idx in
                   let real = renderedUsers[idx].comparable
                   guard !real.isEmpty else { return false }
                   return real == item.comparableText
                       || real.contains(item.comparableText)
                       || item.comparableText.contains(real)
               }) {
                claimedIndices.insert(matchedIdx)
                continue
            }

            // Pass 2: positional match when an attachment-only or CLI-reformatted turn
            // landed strictly beyond the submission anchor after the host acknowledged the send.
            let allowPositionalFallback = anchorIdx != nil
                || item.baselineRenderedUserCount == 0
                || item.comparableText.isEmpty
                || item.attachmentCount > 0
            if item.deliveryState.isDeliveredToHost,
               allowPositionalFallback,
               let positionalIdx = candidateIndices.first(where: { idx in
                   if let anchorIdx {
                       return idx > anchorIdx
                   }
                   return idx >= item.baselineRenderedUserCount
               }) {
                claimedIndices.insert(positionalIdx)
                continue
            }

            // Pass 3: expire stale `.sent` / `.terminalQueued` messages once the agent settles idle.
            // Never auto-expire `.sending` or `.failed` messages.
            if item.deliveryState.isDeliveredToHost,
               !isAgentActive,
               now.timeIntervalSince(item.createdAt) >= staleSentExpirySeconds {
                continue
            }

            remaining.append(item)
        }

        return remaining
    }

    private static func appendCommittedTurn(
        _ turn: RemoteAgentTurn,
        isRunningLatest: Bool,
        into result: inout [RenderedThreadEntry]
    ) {
        if let prompt = turn.prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            result.append(RenderedThreadEntry(
                id: "\(turn.id):prompt",
                turnID: turn.id,
                kind: .userPrompt(text: prompt)
            ))
        }

        if let timeline = turn.timeline, !timeline.isEmpty {
            let lastMsgBlockID = timeline.last(where: { $0.kind == "assistant_message" })?.id
            for block in timeline {
                switch block.kind {
                case "assistant_message":
                    if let text = block.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                        let isLast = block.id == lastMsgBlockID
                        result.append(RenderedThreadEntry(
                            id: block.id,
                            turnID: turn.id,
                            kind: .assistantMessage(
                                text: text,
                                isLastInTurn: isLast,
                                duration: isLast ? turn.duration : nil,
                                isProvisional: false
                            )
                        ))
                    }
                case "tool_group":
                    if let steps = block.tools, !steps.isEmpty {
                        result.append(RenderedThreadEntry(
                            id: block.id,
                            turnID: turn.id,
                            kind: .toolGroup(
                                steps: steps,
                                duration: block.duration,
                                isRunning: (block.is_running == true) && isRunningLatest
                            )
                        ))
                    }
                default:
                    break
                }
            }
        } else {
            // Backward compatibility with older Mac builds that predate `turn.timeline`:
            // keep all assistant prose blocks visible in order (never hiding earlier prose
            // inside the collapsed work box), placing tools right before the final response
            // when multiple responses exist.
            let nonEmptyResponses = turn.responses
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if nonEmptyResponses.count > 1 {
                for idx in 0..<(nonEmptyResponses.count - 1) {
                    result.append(RenderedThreadEntry(
                        id: "\(turn.id):msg:\(idx)",
                        turnID: turn.id,
                        kind: .assistantMessage(
                            text: nonEmptyResponses[idx],
                            isLastInTurn: false,
                            duration: nil,
                            isProvisional: false
                        )
                    ))
                }
                if !turn.tools.isEmpty {
                    result.append(RenderedThreadEntry(
                        id: "\(turn.id):tools:0",
                        turnID: turn.id,
                        kind: .toolGroup(
                            steps: turn.tools,
                            duration: turn.duration,
                            isRunning: isRunningLatest
                        )
                    ))
                }
                let lastIdx = nonEmptyResponses.count - 1
                result.append(RenderedThreadEntry(
                    id: "\(turn.id):msg:\(lastIdx)",
                    turnID: turn.id,
                    kind: .assistantMessage(
                        text: nonEmptyResponses[lastIdx],
                        isLastInTurn: true,
                        duration: turn.duration,
                        isProvisional: false
                    )
                ))
            } else {
                if !turn.tools.isEmpty {
                    result.append(RenderedThreadEntry(
                        id: "\(turn.id):tools:0",
                        turnID: turn.id,
                        kind: .toolGroup(
                            steps: turn.tools,
                            duration: turn.duration,
                            isRunning: isRunningLatest
                        )
                    ))
                }
                if let only = nonEmptyResponses.first {
                    result.append(RenderedThreadEntry(
                        id: "\(turn.id):msg:0",
                        turnID: turn.id,
                        kind: .assistantMessage(
                            text: only,
                            isLastInTurn: true,
                            duration: turn.duration,
                            isProvisional: false
                        )
                    ))
                }
            }
        }

        if !turn.diffs.isEmpty {
            let mergedDiffs = RemoteAgentCodeDiff.merged(from: turn.diffs)
            result.append(RenderedThreadEntry(
                id: "\(turn.id):diffs",
                turnID: turn.id,
                kind: .changedFiles(diffs: mergedDiffs)
            ))
        }
    }

    /// Projects live hook snapshot messages into stable FNV-1a-keyed turn entries
    /// matching Mac's `AgentConversationTurnBuilder` IDs so transitioning to full
    /// detail preserves SwiftUI identity without visual swaps.
    private static func appendLiveSnapshotMessages(
        _ messages: [RemoteAgentMessage],
        into result: inout [RenderedThreadEntry]
    ) {
        var seenBaseIDs: [String: Int] = [:]
        var currentTurnID: String?
        var messageOrdinal = 0

        func startTurn(seed: String) -> String {
            let trimmed = seed.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = "t-\(String(stableFNV1a64(String(trimmed.prefix(256))), radix: 16))"
            let occ = seenBaseIDs[base, default: 0]
            seenBaseIDs[base] = occ + 1
            let turnID = occ == 0 ? base : "\(base)#\(occ)"
            currentTurnID = turnID
            messageOrdinal = 0
            return turnID
        }

        for msg in messages {
            let trimmed = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if msg.is_user {
                let turnID = startTurn(seed: trimmed)
                result.append(RenderedThreadEntry(
                    id: "\(turnID):prompt",
                    turnID: turnID,
                    kind: .userPrompt(text: trimmed)
                ))
            } else {
                let turnID = currentTurnID ?? startTurn(seed: trimmed)
                result.append(RenderedThreadEntry(
                    id: "\(turnID):msg:\(messageOrdinal)",
                    turnID: turnID,
                    kind: .assistantMessage(
                        text: trimmed,
                        isLastInTurn: true,
                        duration: nil,
                        isProvisional: true
                    )
                ))
                messageOrdinal += 1
            }
        }
    }

    private struct LiveTurnSegment {
        let prompt: String?
        var replies: [String]
    }

    /// Reconciles the ordered live hook message tail onto `committedTurns` by
    /// sequence alignment instead of scalar `lastPrompt`/`lastReply` checks.
    /// This preserves per-turn pairing (U1 -> A1 -> U2 -> A2) even when disk
    /// transcripts lag behind multiple turns, when prompts repeat verbatim, or
    /// when a new turn starts before the previous turn's reply finishes flushing.
    private static func appendProvisionalTail(
        from liveAgent: RemoteAgent,
        committedTurns: [RemoteAgentTurn],
        into result: inout [RenderedThreadEntry]
    ) {
        let liveTurns = buildLiveTurnSegments(from: liveAgent, committedTurns: committedTurns)
        guard !liveTurns.isEmpty else { return }

        let committedPrompts = committedTurns.map { normalizedText($0.prompt) }
        let alignment = alignLiveTurns(liveTurns, against: committedTurns, committedPrompts: committedPrompts)

        switch alignment {
        case .stale:
            return

        case .aligned(let matchedCount):
            if matchedCount > 0, let lastCommitted = committedTurns.last {
                let alignedLive = liveTurns[matchedCount - 1]
                appendMissingReplies(
                    alignedLive.replies,
                    toCommittedTurn: lastCommitted,
                    committedTurns: committedTurns,
                    liveTurns: liveTurns,
                    matchedCount: matchedCount,
                    isAgentActive: liveAgent.status.isActive,
                    into: &result
                )
            }

            let trailingTurns = liveTurns.dropFirst(matchedCount)
            guard !trailingTurns.isEmpty else { return }

            var seenTurnIDs = Set(committedTurns.map(\.id))
            var seenBaseIDs: [String: Int] = [:]
            for turn in committedTurns {
                let base = baseTurnID(from: turn.id)
                seenBaseIDs[base, default: 0] += 1
            }

            for liveTurn in trailingTurns {
                let seed = liveTurn.prompt ?? liveTurn.replies.first ?? ""
                let base = "t-\(String(stableFNV1a64(String(seed.prefix(256))), radix: 16))"
                var occ = seenBaseIDs[base, default: 0]
                var candidate = occ == 0 ? base : "\(base)#\(occ)"
                while seenTurnIDs.contains(candidate) {
                    occ += 1
                    candidate = "\(base)#\(occ)"
                }
                seenBaseIDs[base] = occ + 1
                seenTurnIDs.insert(candidate)

                if let prompt = liveTurn.prompt {
                    result.append(RenderedThreadEntry(
                        id: "\(candidate):prompt",
                        turnID: candidate,
                        kind: .userPrompt(text: prompt)
                    ))
                }
                for (replyIndex, reply) in liveTurn.replies.enumerated() {
                    result.append(RenderedThreadEntry(
                        id: "\(candidate):msg:\(replyIndex)",
                        turnID: candidate,
                        kind: .assistantMessage(
                            text: reply,
                            isLastInTurn: replyIndex == liveTurn.replies.count - 1,
                            duration: nil,
                            isProvisional: true
                        )
                    ))
                }
            }
        }
    }

    private enum LiveTurnAlignment {
        case stale
        case aligned(matchedPrefixCount: Int)
    }

    private static func buildLiveTurnSegments(
        from liveAgent: RemoteAgent,
        committedTurns: [RemoteAgentTurn]
    ) -> [LiveTurnSegment] {
        let orderedMessages: [RemoteAgentMessage]
        if let explicit = liveAgent.messages, !explicit.isEmpty {
            orderedMessages = explicit
        } else {
            // Legacy fallback when the host did not transmit `messages[]`:
            // never pair a stale previous-turn `last_assistant_message` after a
            // newly started prompt while the agent is still working.
            var synthesized: [RemoteAgentMessage] = []
            let prompt = normalizedText(liveAgent.last_user_prompt)
            let reply = normalizedText(liveAgent.last_assistant_message)
            if let prompt {
                synthesized.append(RemoteAgentMessage(is_user: true, text: prompt))
            }
            if let reply {
                let lastCommittedPrompt = normalizedText(committedTurns.last?.prompt)
                let isNewPrompt = (prompt != nil && prompt != lastCommittedPrompt)
                let replyAlreadyInEarlierTurn = committedTurns.contains { turn in
                    turn.responses.contains { existing in
                        let norm = existing.trimmingCharacters(in: .whitespacesAndNewlines)
                        return norm == reply || norm.hasSuffix(reply)
                    }
                }
                if !(isNewPrompt && liveAgent.status.isActive && replyAlreadyInEarlierTurn) {
                    synthesized.append(RemoteAgentMessage(is_user: false, text: reply))
                }
            }
            orderedMessages = synthesized
        }

        var segments: [LiveTurnSegment] = []
        for msg in orderedMessages {
            guard let trimmed = normalizedText(msg.text) else { continue }
            if msg.is_user {
                segments.append(LiveTurnSegment(prompt: trimmed, replies: []))
            } else if segments.isEmpty {
                segments.append(LiveTurnSegment(prompt: nil, replies: [trimmed]))
            } else {
                if segments[segments.count - 1].replies.last != trimmed {
                    segments[segments.count - 1].replies.append(trimmed)
                }
            }
        }
        return segments
    }

    private static func alignLiveTurns(
        _ liveTurns: [LiveTurnSegment],
        against committedTurns: [RemoteAgentTurn],
        committedPrompts: [String?]
    ) -> LiveTurnAlignment {
        let committedCount = committedTurns.count
        let liveCount = liveTurns.count
        guard committedCount > 0 else { return .aligned(matchedPrefixCount: 0) }

        // 1. Find the longest suffix of `committedTurns` matching a prefix of `liveTurns`,
        // verifying reply compatibility on overlapping turns so repeated prompts
        // (e.g. "continue" twice) align to the right turn boundary.
        // Pre-trim committed responses once outside the overlap loop to avoid O(min(N,M)^2) reallocations.
        let maxOverlap = min(committedCount, liveCount, 16)
        if maxOverlap > 0 {
            var trimmedCommittedResponsesCache: [Int: [String]] = [:]
            for overlap in stride(from: maxOverlap, through: 1, by: -1) {
                let committedStart = committedCount - overlap
                var promptsCompatible = true
                var repliesCompatible = true
                var hasExplicitPromptMatch = false

                for k in 0..<overlap {
                    let cIdx = committedStart + k
                    let cPrompt = committedPrompts[cIdx]
                    let lPrompt = liveTurns[k].prompt
                    if let lPrompt {
                        if cPrompt != lPrompt {
                            promptsCompatible = false
                            break
                        }
                        hasExplicitPromptMatch = true
                    } else if overlap > 1 {
                        // Only allow a leading promptless segment to align when
                        // paired with subsequent explicit prompt matches or as a
                        // single-segment reply continuation.
                        if k != 0 {
                            promptsCompatible = false
                            break
                        }
                    }

                    // If both the committed turn and the live segment already have
                    // replies, verify they don't contradict an earlier turn when
                    // disambiguating repeated prompts.
                    let committedTurn = committedTurns[cIdx]
                    let liveReplies = liveTurns[k].replies
                    if !committedTurn.responses.isEmpty && !liveReplies.isEmpty {
                        let committedNorms: [String]
                        if let cached = trimmedCommittedResponsesCache[cIdx] {
                            committedNorms = cached
                        } else {
                            let computed = committedTurn.responses.map {
                                $0.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                            trimmedCommittedResponsesCache[cIdx] = computed
                            committedNorms = computed
                        }
                        let hasAnyOverlap = liveReplies.contains { liveReply in
                            committedNorms.contains { cReply in
                                cReply == liveReply
                                    || cReply.hasSuffix(liveReply)
                                    || liveReply.hasSuffix(cReply)
                            }
                        }
                        let isTailOverlap = (k == overlap - 1)
                        if !hasAnyOverlap && !isTailOverlap {
                            repliesCompatible = false
                            break
                        }
                        // Even at the tail overlap, if there are MORE live turns
                        // after `k`, a completely different reply on a repeated
                        // prompt means `liveTurns[k]` belongs to a later turn.
                        if !hasAnyOverlap && isTailOverlap && overlap > 1 {
                            repliesCompatible = false
                            break
                        }
                    }
                }

                if promptsCompatible && repliesCompatible && (hasExplicitPromptMatch || overlap == 1) {
                    return .aligned(matchedPrefixCount: overlap)
                }
            }
        }

        // 2. If `liveTurns` matches a contiguous slice strictly earlier inside
        // `committedTurns`, the live snapshot is lagging behind disk — append nothing.
        if liveCount <= committedCount, liveTurns.allSatisfy({ $0.prompt != nil }) {
            let maxStart = committedCount - liveCount
            for start in 0..<maxStart {
                var sliceMatches = true
                for k in 0..<liveCount {
                    if committedPrompts[start + k] != liveTurns[k].prompt {
                        sliceMatches = false
                        break
                    }
                }
                if sliceMatches {
                    return .stale
                }
            }
        }

        // 3. No overlap with committed history (e.g., live snapshot only holds newer
        // turns beyond the committed tail): append all live turns in order.
        return .aligned(matchedPrefixCount: 0)
    }

    private static func appendMissingReplies(
        _ liveReplies: [String],
        toCommittedTurn committedTurn: RemoteAgentTurn,
        committedTurns: [RemoteAgentTurn],
        liveTurns: [LiveTurnSegment],
        matchedCount: Int,
        isAgentActive: Bool,
        into result: inout [RenderedThreadEntry]
    ) {
        let committedResponses = committedTurn.responses
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var nextOrdinal = committedResponses.count
        let committedStart = committedTurns.count - matchedCount

        // Keep any newly appended provisional reply inside `committedTurn` before
        // its trailing changed-files card (if present).
        var insertIndex = result.endIndex
        if let last = result.last, last.id == "\(committedTurn.id):diffs" {
            insertIndex = result.index(before: result.endIndex)
        }

        var appendedAny = false
        for reply in liveReplies {
            if reply == "[回复完成]", !committedResponses.isEmpty { continue }
            let alreadyCommitted = committedResponses.contains { existing in
                existing == reply || existing.hasSuffix(reply)
            } || matchesCommittedThinkingStep(reply, in: committedTurn)
            guard !alreadyCommitted else { continue }
            if isDriftedEarlierReply(
                reply,
                committedTurns: committedTurns,
                liveTurns: liveTurns,
                committedStart: committedStart,
                matchedCount: matchedCount,
                lastCommittedResponses: committedResponses,
                isAgentActive: isAgentActive
            ) {
                continue
            }

            let entry = RenderedThreadEntry(
                id: "\(committedTurn.id):msg:\(nextOrdinal)",
                turnID: committedTurn.id,
                kind: .assistantMessage(
                    text: reply,
                    isLastInTurn: true,
                    duration: nil,
                    isProvisional: true
                )
            )
            if appendedAny {
                // Demote previously appended provisional reply in this turn.
                let prevIdx = result.index(before: insertIndex)
                if case .assistantMessage(let prevText, true, let prevDur, let prevProv) = result[prevIdx].kind,
                   result[prevIdx].turnID == committedTurn.id {
                    result[prevIdx] = RenderedThreadEntry(
                        id: result[prevIdx].id,
                        turnID: result[prevIdx].turnID,
                        kind: .assistantMessage(
                            text: prevText,
                            isLastInTurn: false,
                            duration: prevDur,
                            isProvisional: prevProv
                        )
                    )
                }
            } else {
                // Demote any prior committed assistant message marked `isLastInTurn` in this turn
                // (scan backward from insertion point so historical turns are never traversed).
                var idx = insertIndex
                while idx > result.startIndex {
                    idx = result.index(before: idx)
                    if result[idx].turnID != committedTurn.id {
                        break
                    }
                    if case .assistantMessage(let prevText, true, let prevDur, let prevProv) = result[idx].kind {
                        result[idx] = RenderedThreadEntry(
                            id: result[idx].id,
                            turnID: result[idx].turnID,
                            kind: .assistantMessage(
                                text: prevText,
                                isLastInTurn: false,
                                duration: prevDur,
                                isProvisional: prevProv
                            )
                        )
                    }
                }
            }
            result.insert(entry, at: insertIndex)
            insertIndex = result.index(after: insertIndex)
            nextOrdinal += 1
            appendedAny = true
        }
    }

    private static func isDriftedEarlierReply(
        _ reply: String,
        committedTurns: [RemoteAgentTurn],
        liveTurns: [LiveTurnSegment],
        committedStart: Int,
        matchedCount: Int,
        lastCommittedResponses: [String],
        isAgentActive: Bool
    ) -> Bool {
        guard lastCommittedResponses.isEmpty, committedTurns.count > 1 else { return false }
        let searchStart = max(0, committedTurns.count - 1 - 8)
        for idx in searchStart..<(committedTurns.count - 1) {
            let matchesEarlier = committedTurns[idx].responses.contains { raw in
                let existing = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return existing == reply || existing.hasSuffix(reply)
            }
            guard matchesEarlier else { continue }
            if idx >= committedStart && (idx - committedStart) < matchedCount {
                let alignedEarlierLive = liveTurns[idx - committedStart]
                let earlierLiveAccountedForReply = alignedEarlierLive.replies.contains { liveReply in
                    liveReply == reply || liveReply.hasSuffix(reply) || reply.hasSuffix(liveReply)
                }
                if !earlierLiveAccountedForReply {
                    return true
                }
            } else if isAgentActive {
                return true
            }
        }
        return false
    }

    private static func normalizedText(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func baseTurnID(from id: String) -> String {
        guard let hashIdx = id.lastIndex(of: "#") else { return id }
        let suffix = id[id.index(after: hashIdx)...]
        return (!suffix.isEmpty && suffix.allSatisfy(\.isNumber)) ? String(id[..<hashIdx]) : id
    }

    private static func matchesCommittedThinkingStep(
        _ text: String,
        in turn: RemoteAgentTurn?
    ) -> Bool {
        guard let turn else { return false }
        let candidate = normalizedThinkingSample(text)
        guard !candidate.isEmpty else { return false }
        let timelineSteps = (turn.timeline ?? []).flatMap { $0.tools ?? [] }
        for step in turn.tools + timelineSteps where step.category == "thinking" {
            let thought = normalizedThinkingSample(step.input)
            guard !thought.isEmpty else { continue }
            if thought == candidate {
                return true
            }
            let prefixLen = min(candidate.count, thought.count)
            if prefixLen >= 48 && candidate.prefix(prefixLen) == thought.prefix(prefixLen) {
                return true
            }
        }
        return false
    }

    private static func normalizedThinkingSample(_ text: String) -> String {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("…") {
            trimmed = String(trimmed.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    static func stableFNV1a64(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return hash
    }
}
