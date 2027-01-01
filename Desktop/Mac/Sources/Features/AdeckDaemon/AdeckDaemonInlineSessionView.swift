#if os(macOS)
import AppKit
import AdeckHUD
import SwiftUI

// MARK: - Unified AdeckDaemon -> Winc Conversation Adapter

/// Converts AdeckDaemon `AdeckDaemonMessage` snapshots + live streaming deltas into the
/// exact same `AgentConversationTurn` model rendered by ordinary Agent sessions
/// (`AgentSessionDetailView` + `WincConversationView`), eliminating per-message
/// SwiftUI scroll lag and ensuring visual/interaction parity across all Agents.
enum AdeckDaemonConversationTurnBuilder {
    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoStandard: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parseDate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return isoFractional.date(from: raw) ?? isoStandard.date(from: raw)
    }

    /// Produces a deterministic UUID from a stable string key so Winc/SwiftUI
    /// diffing never thrashes message identities across streaming ticks.
    static func stableUUID(for key: String) -> UUID {
        var h1: UInt64 = 14695981039346656037
        var h2: UInt64 = 0x9E3779B97F4A7C15
        for byte in key.utf8 {
            h1 ^= UInt64(byte)
            h1 &*= 1099511628211
            h2 ^= UInt64(byte) &+ 0x517CC1B727220A95
            h2 &*= 6364136223846793005
        }
        var bytes: [UInt8] = Array(repeating: 0, count: 16)
        for i in 0..<8 {
            bytes[i] = UInt8(truncatingIfNeeded: h1 >> (i * 8))
            bytes[i + 8] = UInt8(truncatingIfNeeded: h2 >> (i * 8))
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    /// Strips the per-turn `"\(turnID):"` prefix added by `makeAgentToolUse` so
    /// lazy `/v1/agent-core/session/tool-output` queries match the raw transcript
    /// tool ID inside `adeck-daemon`.
    static func rawActivityID(forToolID toolID: String, turnID: String) -> String {
        let prefix = "\(turnID):"
        if toolID.hasPrefix(prefix) {
            return String(toolID.dropFirst(prefix.count))
        }
        return toolID
    }

    private static func makeAgentToolUse(
        _ activity: AdeckDaemonToolActivity,
        turnID: String,
        fallbackTimestamp: Date?,
        hydratedToolOutputs: [String: String] = [:]
    ) -> AgentToolUse {
        let status: AgentToolUse.Status = switch activity.status.lowercased() {
        case "running": .running
        case "failed", "error": .failed
        default: .completed
        }
        let scopedID = "\(turnID):\(activity.id)"
        let resolvedOutput = hydratedToolOutputs[scopedID]
            ?? hydratedToolOutputs[activity.id]
            ?? activity.output
        let resolvedTimestamp = activity.timestampSecs.map { Date(timeIntervalSince1970: $0) }
            ?? fallbackTimestamp
        let resolvedHasOutput = activity.hasOutput ?? !(resolvedOutput?.isEmpty ?? true)
        return AgentToolUse(
            id: scopedID,
            name: activity.name,
            input: activity.input,
            output: resolvedOutput,
            hasOutput: resolvedHasOutput,
            status: status,
            turnID: turnID,
            timestamp: resolvedTimestamp,
            checklistMeta: activity.checklistMeta
        )
    }

    private static func scopedStreamTool(
        _ tool: AgentToolUse,
        turnID: String,
        fallbackTimestamp: Date?,
        hydratedToolOutputs: [String: String] = [:]
    ) -> AgentToolUse {
        let scopedID = "\(turnID):\(tool.id)"
        let resolvedOutput = hydratedToolOutputs[scopedID]
            ?? hydratedToolOutputs[tool.id]
            ?? tool.output
        let resolvedHasOutput = tool.hasOutput || !(resolvedOutput?.isEmpty ?? true)
        return AgentToolUse(
            id: scopedID,
            name: tool.name,
            input: tool.input,
            output: resolvedOutput,
            hasOutput: resolvedHasOutput,
            status: tool.status,
            turnID: turnID,
            timestamp: tool.timestamp ?? fallbackTimestamp,
            checklistMeta: tool.checklistMeta
        )
    }

    /// Slices an incremental `/v1/agent-core/session/stream` snapshot down to
    /// ONLY the active trailing Bot turn's tools and diffs so earlier turns'
    /// steps never bleed into an active turn.
    static func filterLiveStreamItemsForActiveTurn(
        streamTools: [AgentToolUse],
        streamDiffs: [AgentCodeDiff],
        messages: [AdeckDaemonMessage],
        liveTranscriptTurn: AdeckDaemonLiveTranscriptTurn?
    ) -> (tools: [AgentToolUse], diffs: [AgentCodeDiff]) {
        guard !streamTools.isEmpty || !streamDiffs.isEmpty else { return ([], []) }

        let lastUserIndex = messages.lastIndex(where: { $0.role == .user })
        let completedMessages: ArraySlice<AdeckDaemonMessage> = if let lastUserIndex {
            messages[..<lastUserIndex]
        } else {
            messages[...]
        }
        var completedToolIDs = Set<String>()
        var completedDiffIDs = Set<String>()
        for msg in completedMessages where msg.role != .user {
            for act in msg.activities {
                completedToolIDs.insert(act.id)
            }
            for diff in msg.diffs {
                completedDiffIDs.insert(diff.id)
            }
        }

        let activeTurnStartDate: Date? = liveTranscriptTurn?.startedAtSecs.map {
            Date(timeIntervalSince1970: $0)
        } ?? lastUserIndex.flatMap { parseDate(messages[$0].createdAt) }

        func isTimestampInActiveWindow(_ date: Date?) -> Bool {
            guard let start = activeTurnStartDate, let date else { return true }
            return date.timeIntervalSince(start) >= -15.0
        }

        let explicitTurnID = liveTranscriptTurn?.turnID?.trimmingCharacters(in: .whitespacesAndNewlines)
        var targetStreamTurnID: String? = (explicitTurnID?.isEmpty == false) ? explicitTurnID : nil
        if targetStreamTurnID == nil {
            for tool in streamTools.reversed() {
                if !completedToolIDs.contains(tool.id),
                   isTimestampInActiveWindow(tool.timestamp),
                   let tid = tool.turnID?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !tid.isEmpty {
                    targetStreamTurnID = tid
                    break
                }
            }
        }
        if targetStreamTurnID == nil {
            for diff in streamDiffs.reversed() {
                if !completedDiffIDs.contains(diff.id),
                   isTimestampInActiveWindow(diff.timestamp),
                   let tid = diff.turnID?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !tid.isEmpty {
                    targetStreamTurnID = tid
                    break
                }
            }
        }

        let userCount = messages.count(where: { $0.role == .user })
        let hasPriorCompletedTurns = completedMessages.contains(where: { $0.role != .user })

        func matchesActiveTurn(
            id: String,
            turnID: String?,
            timestamp: Date?,
            completedIDs: Set<String>
        ) -> Bool {
            if completedIDs.contains(id) { return false }
            if let targetStreamTurnID {
                if let tid = turnID?.trimmingCharacters(in: .whitespacesAndNewlines), !tid.isEmpty {
                    return tid == targetStreamTurnID
                }
                return activeTurnStartDate != nil && timestamp != nil && isTimestampInActiveWindow(timestamp)
            }
            if activeTurnStartDate != nil {
                if let timestamp {
                    return isTimestampInActiveWindow(timestamp)
                }
                return !hasPriorCompletedTurns && userCount <= 1
            }
            return !hasPriorCompletedTurns && userCount <= 1
        }

        let filteredTools = streamTools.filter {
            matchesActiveTurn(
                id: $0.id,
                turnID: $0.turnID,
                timestamp: $0.timestamp,
                completedIDs: completedToolIDs
            )
        }
        let filteredDiffs = streamDiffs.filter {
            matchesActiveTurn(
                id: $0.id,
                turnID: $0.turnID,
                timestamp: $0.timestamp,
                completedIDs: completedDiffIDs
            )
        }
        return (filteredTools, filteredDiffs)
    }

    static func buildTurns(
        messages: [AdeckDaemonMessage],
        streamingText: String?,
        streamingActivities: [AdeckDaemonToolActivity] = [],
        isRunning: Bool,
        liveTranscriptTurn: AdeckDaemonLiveTranscriptTurn? = nil,
        liveStreamTools: [AgentToolUse] = [],
        liveStreamDiffs: [AgentCodeDiff] = [],
        hydratedToolOutputs: [String: String] = [:]
    ) -> [AgentConversationTurn] {
        struct PendingTurn {
            let id: String
            var prompt: ConversationMessage?
            var responses: [ConversationMessage]
            var tools: [AgentToolUse]
            var diffs: [AgentCodeDiff]
            var seenActivityIDs: Set<String>
            var seenDiffIDs: Set<String>
            var startedAt: Date?
            var endedAt: Date?
        }

        var pending: [PendingTurn] = []
        pending.reserveCapacity(max(1, messages.count / 2 + 1))

        for message in messages {
            let createdAt = parseDate(message.createdAt)
            let updatedAt = parseDate(message.updatedAt) ?? createdAt
            switch message.role {
            case .user:
                let promptMsg = ConversationMessage(
                    id: stableUUID(for: "sa-user:\(message.id)"),
                    isUser: true,
                    text: message.content,
                    turnID: message.id,
                    timestamp: createdAt
                )
                pending.append(PendingTurn(
                    id: message.id,
                    prompt: promptMsg,
                    responses: [],
                    tools: [],
                    diffs: [],
                    seenActivityIDs: [],
                    seenDiffIDs: [],
                    startedAt: createdAt,
                    endedAt: updatedAt
                ))

            case .assistant, .system:
                let trimmed = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
                let hasActivities = !message.activities.isEmpty
                let hasDiffs = !message.diffs.isEmpty
                let hasSegments = message.responseSegments.contains {
                    !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                guard !trimmed.isEmpty || hasActivities || hasDiffs || hasSegments else { continue }
                let turnID = pending.last?.id ?? message.id
                let fallbackToolTimestamp = pending.last?.startedAt ?? createdAt
                if pending.isEmpty {
                    pending.append(PendingTurn(
                        id: message.id,
                        prompt: nil,
                        responses: [],
                        tools: [],
                        diffs: [],
                        seenActivityIDs: [],
                        seenDiffIDs: [],
                        startedAt: createdAt,
                        endedAt: updatedAt
                    ))
                }
                let lastIdx = pending.count - 1
                if let startedSecs = message.turnStartedAtSecs {
                    let transcriptStart = Date(timeIntervalSince1970: startedSecs)
                    if pending[lastIdx].startedAt == nil {
                        pending[lastIdx].startedAt = transcriptStart
                    }
                }
                for act in message.activities {
                    if pending[lastIdx].seenActivityIDs.insert(act.id).inserted {
                        pending[lastIdx].tools.append(
                            makeAgentToolUse(
                                act,
                                turnID: turnID,
                                fallbackTimestamp: fallbackToolTimestamp,
                                hydratedToolOutputs: hydratedToolOutputs
                            )
                        )
                    }
                }
                for diff in message.diffs {
                    if pending[lastIdx].seenDiffIDs.insert(diff.id).inserted {
                        pending[lastIdx].diffs.append(diff.toAgentCodeDiff(fallbackTurnID: turnID))
                    }
                }
                let nonEmptySegments = message.responseSegments.filter {
                    !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                let responseFallbackTimestamp = message.turnEndedAtSecs.map {
                    Date(timeIntervalSince1970: $0)
                } ?? updatedAt
                if nonEmptySegments.count > 1 {
                    for (segIdx, seg) in nonEmptySegments.enumerated() {
                        let segTs = seg.timestampSecs.map { Date(timeIntervalSince1970: $0) }
                            ?? responseFallbackTimestamp
                        let responseMsg = ConversationMessage(
                            id: stableUUID(for: "sa-resp:\(message.id):\(segIdx)"),
                            isUser: false,
                            text: seg.text,
                            turnID: turnID,
                            timestamp: segTs
                        )
                        pending[lastIdx].responses.append(responseMsg)
                    }
                } else if !trimmed.isEmpty {
                    let responseMsg = ConversationMessage(
                        id: stableUUID(for: "sa-resp:\(message.id)"),
                        isUser: false,
                        text: message.content,
                        turnID: turnID,
                        timestamp: responseFallbackTimestamp
                    )
                    pending[lastIdx].responses.append(responseMsg)
                }
                if let endedSecs = message.turnEndedAtSecs {
                    pending[lastIdx].endedAt = Date(timeIntervalSince1970: endedSecs)
                } else if let updatedAt {
                    pending[lastIdx].endedAt = updatedAt
                }
            }
        }

        let hasLiveStreamingText = streamingText?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty == false
        let shouldOverlayLiveTurn = isRunning || hasLiveStreamingText

        if shouldOverlayLiveTurn {
            let liveActivitiesFromSnapshot = liveTranscriptTurn?.activities ?? []
            let hasCanonicalLiveTools = !liveStreamTools.isEmpty || !liveActivitiesFromSnapshot.isEmpty
            let hasLiveDiffs = !liveStreamDiffs.isEmpty || !(liveTranscriptTurn?.diffs.isEmpty ?? true)

            if hasCanonicalLiveTools || hasLiveDiffs || !streamingActivities.isEmpty {
                let turnID = pending.last?.id ?? "__adeck_daemon_streaming__"
                if pending.isEmpty {
                    pending.append(PendingTurn(
                        id: turnID,
                        prompt: nil,
                        responses: [],
                        tools: [],
                        diffs: [],
                        seenActivityIDs: [],
                        seenDiffIDs: [],
                        startedAt: liveTranscriptTurn?.startedAtSecs.map { Date(timeIntervalSince1970: $0) } ?? Date(),
                        endedAt: nil
                    ))
                }
                let lastIdx = pending.count - 1
                let toolTimestamp = pending[lastIdx].startedAt

                if hasCanonicalLiveTools {
                    let canonicalTools: [AgentToolUse] = if !liveStreamTools.isEmpty {
                        liveStreamTools.map {
                            scopedStreamTool(
                                $0,
                                turnID: turnID,
                                fallbackTimestamp: toolTimestamp,
                                hydratedToolOutputs: hydratedToolOutputs
                            )
                        }
                    } else {
                        liveActivitiesFromSnapshot.map {
                            makeAgentToolUse(
                                $0,
                                turnID: turnID,
                                fallbackTimestamp: toolTimestamp,
                                hydratedToolOutputs: hydratedToolOutputs
                            )
                        }
                    }

                    for tool in canonicalTools {
                        let rawID = rawActivityID(forToolID: tool.id, turnID: turnID)
                        if let existingIdx = pending[lastIdx].tools.firstIndex(where: { $0.id == tool.id }) {
                            pending[lastIdx].tools[existingIdx] = tool
                        } else {
                            pending[lastIdx].seenActivityIDs.insert(rawID)
                            pending[lastIdx].tools.append(tool)
                        }
                    }

                    // Overlay stdout streaming activities only for exact ID status
                    // updates or brand-new trailing steps not yet flushed to disk,
                    // avoiding duplicate steps when CLI stdout uses synthetic step IDs.
                    let nonThinkingCanonicalCount = canonicalTools.count(where: { !$0.isThinking })
                    var nonThinkingStreamIndex = 0
                    for act in streamingActivities {
                        let scopedID = "\(turnID):\(act.id)"
                        let isThinkingAct = act.name == AgentToolUse.thinkingToolName
                        if let existingIdx = pending[lastIdx].tools.firstIndex(where: { $0.id == scopedID }) {
                            let existing = pending[lastIdx].tools[existingIdx]
                            let incoming = makeAgentToolUse(
                                act,
                                turnID: turnID,
                                fallbackTimestamp: existing.timestamp ?? toolTimestamp,
                                hydratedToolOutputs: hydratedToolOutputs
                            )
                            let mergedStatus: AgentToolUse.Status = (existing.status == .running && incoming.status != .running)
                                ? incoming.status
                                : existing.status
                            pending[lastIdx].tools[existingIdx] = AgentToolUse(
                                id: existing.id,
                                name: existing.name,
                                input: existing.input.isEmpty ? incoming.input : existing.input,
                                output: existing.output ?? incoming.output,
                                hasOutput: existing.hasOutput || incoming.hasOutput,
                                status: mergedStatus,
                                turnID: existing.turnID,
                                timestamp: existing.timestamp ?? incoming.timestamp,
                                checklistMeta: existing.checklistMeta ?? incoming.checklistMeta
                            )
                            if !isThinkingAct { nonThinkingStreamIndex += 1 }
                            continue
                        }
                        if !isThinkingAct {
                            defer { nonThinkingStreamIndex += 1 }
                            if nonThinkingStreamIndex >= nonThinkingCanonicalCount {
                                let tool = makeAgentToolUse(
                                    act,
                                    turnID: turnID,
                                    fallbackTimestamp: toolTimestamp,
                                    hydratedToolOutputs: hydratedToolOutputs
                                )
                                pending[lastIdx].seenActivityIDs.insert(act.id)
                                pending[lastIdx].tools.append(tool)
                            }
                        }
                    }
                } else {
                    for act in streamingActivities {
                        let tool = makeAgentToolUse(
                            act,
                            turnID: turnID,
                            fallbackTimestamp: toolTimestamp,
                            hydratedToolOutputs: hydratedToolOutputs
                        )
                        if let existingIdx = pending[lastIdx].tools.firstIndex(where: { $0.id == tool.id }) {
                            pending[lastIdx].tools[existingIdx] = tool
                        } else {
                            pending[lastIdx].seenActivityIDs.insert(act.id)
                            pending[lastIdx].tools.append(tool)
                        }
                    }
                }

                let activeDiffs: [AgentCodeDiff] = if !liveStreamDiffs.isEmpty {
                    liveStreamDiffs.map { diff in
                        AgentCodeDiff(
                            id: diff.id,
                            toolName: diff.toolName,
                            filePath: diff.filePath,
                            patch: diff.patch,
                            additions: diff.additions,
                            deletions: diff.deletions,
                            turnID: turnID,
                            timestamp: diff.timestamp
                        )
                    }
                } else {
                    (liveTranscriptTurn?.diffs ?? []).map {
                        $0.toAgentCodeDiff(fallbackTurnID: turnID)
                    }
                }
                for diff in activeDiffs {
                    if pending[lastIdx].seenDiffIDs.insert(diff.id).inserted {
                        pending[lastIdx].diffs.append(diff)
                    }
                }
            }
        }

        if let rawStream = streamingText,
           !rawStream.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmedStream = rawStream.trimmingCharacters(in: .whitespacesAndNewlines)
            let alreadyCommitted = pending.last?.responses.last?.text
                .trimmingCharacters(in: .whitespacesAndNewlines) == trimmedStream
            if !alreadyCommitted {
                let turnID = pending.last?.id ?? "__adeck_daemon_streaming__"
                let streamMsg = ConversationMessage(
                    id: stableUUID(for: "sa-stream:\(turnID)"),
                    isUser: false,
                    text: rawStream,
                    turnID: turnID,
                    timestamp: Date()
                )
                if pending.isEmpty {
                    pending.append(PendingTurn(
                        id: turnID,
                        prompt: nil,
                        responses: [streamMsg],
                        tools: [],
                        diffs: [],
                        seenActivityIDs: [],
                        seenDiffIDs: [],
                        startedAt: Date(),
                        endedAt: nil
                    ))
                } else {
                    pending[pending.count - 1].responses.append(streamMsg)
                }
            }
        } else if isRunning && pending.isEmpty {
            pending.append(PendingTurn(
                id: "__adeck_daemon_pending__",
                prompt: nil,
                responses: [],
                tools: [],
                diffs: [],
                seenActivityIDs: [],
                seenDiffIDs: [],
                startedAt: Date(),
                endedAt: nil
            ))
        }

        return pending.map { item in
            let duration: TimeInterval? = {
                guard let start = item.startedAt, let end = item.endedAt else { return nil }
                let delta = end.timeIntervalSince(start)
                return delta >= 0.1 ? delta : nil
            }()
            return AgentConversationTurn(
                id: item.id,
                turnID: item.id,
                prompt: item.prompt,
                responses: item.responses,
                tools: item.tools,
                diffs: item.diffs,
                startedAt: item.startedAt,
                endedAt: item.endedAt,
                duration: duration
            )
        }
    }
}

// MARK: - Unified AdeckDaemon Winc Conversation View

/// Shared GPU-accelerated `WincConversationView` host used by both the inline
/// AdeckDaemon workspace and the standalone AdeckDaemon window so AdeckDaemon has
/// identical scrolling performance, typography, search (`⌘F`), copy/expand menus,
/// diff review, lazy tool outputs, live transcript push, and floating scroll pill
/// as every other Agent session in Adeck.
struct AdeckDaemonConversationTranscriptView: View {
    let conversationID: String
    var isVisible: Bool = true
    let messages: [AdeckDaemonMessage]
    let workingDirectory: String?
    let isRunning: Bool
    let isWaitingAttention: Bool
    var transcriptAgentID: String? = nil
    var transcriptPath: String? = nil
    var liveTranscriptTurn: AdeckDaemonLiveTranscriptTurn? = nil
    let emptyTitle: String
    let emptySubtitle: String
    let palette: CodexThreadPalette
    @Binding var isSearchVisible: Bool
    @Binding var searchFocusTrigger: Int
    @Binding var scrollToBottomTrigger: Int
    var onPreviewImages: (([ConversationImageLightboxItem], Int) -> Void)? = nil

    @ObservedObject private var streaming = AdeckDaemonStore.shared.streamingBuffer

    @State private var expansionState = AgentPreviewExpansionState()
    @State private var copiedPromptTurnID: String?
    @State private var copiedPromptResetTask: Task<Void, Never>?
    @State private var copyToastMessage: String?
    @State private var copyToastResetTask: Task<Void, Never>?
    @State private var materializedImageURLs: [String: URL] = [:]
    @State private var imageMaterializeTask: Task<Void, Never>?
    @State private var liveStreamState: AgentSessionDetailLoader.PreloadedStreamState?
    @State private var hydratedToolOutputs: [String: String] = [:]
    @State private var lazyToolFetchTasks: [String: Task<Void, Never>] = [:]
    @State private var docRevision: Int = 0
    @State private var followBox = FollowStateBox()
    @State private var documentCacheBox = DocumentCacheBox()
    @State private var floatingIndicator: AgentTranscriptFloatingIndicator = .hidden
    @State private var programmaticScrollTask: Task<Void, Never>?
    @State private var searchQuery = ""
    @State private var searchOptions = AgentSessionSearchOptions()
    @State private var nativeSearchMatchCount = 0
    @State private var nativeSearchHasError = false
    @State private var activeSearchMatchIndex = 0
    @State private var searchScrollToken = 0
    @State private var scrollToTurnID: String?
    @State private var scrollToTurnToken = 0
    @StateObject private var reviewBox = ConversationTurnReviewBox()
    @FocusState private var isSearchFieldFocused: Bool
    @State private var reducedChecklist: AgentSessionChecklist?

    @MainActor
    private final class FollowStateBox {
        var state = AgentTranscriptFollowState()
    }

    @MainActor
    private final class DocumentCacheBox {
        var contentFingerprint: Int?
        var expansionState: AgentPreviewExpansionState?
        var workingDirectory: String?
        var runningStatusText: String?
        var turns: [AgentConversationTurn] = []
        var reviewEntries: [ConversationTurnReviewEntry] = []
        var document: WincConversationDocument?
    }

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasSearchQuery: Bool {
        !trimmedSearchQuery.isEmpty
    }

    private var activeSearchPosition: Int {
        guard nativeSearchMatchCount > 0 else { return 0 }
        return min(activeSearchMatchIndex, nativeSearchMatchCount - 1) + 1
    }

    private var matchingStreamingText: String? {
        let text = streaming.displayedText(for: conversationID)
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    private var matchingStreamingActivities: [AdeckDaemonToolActivity] {
        streaming.activities(for: conversationID)
    }

    private var matchingStreamingStatus: String? {
        streaming.statusText(for: conversationID)
    }

    private var liveStreamTaskKey: String {
        guard isVisible,
              isRunning,
              let agentID = transcriptAgentID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !agentID.isEmpty,
              let path = transcriptPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else {
            return ""
        }
        return "\(conversationID)\u{0}\(agentID)\u{0}\(path)"
    }

    private var filteredLiveStreamItems: (tools: [AgentToolUse], diffs: [AgentCodeDiff]) {
        guard let stream = liveStreamState,
              let path = transcriptPath,
              stream.transcriptPath == path else {
            return ([], [])
        }
        return AdeckDaemonConversationTurnBuilder.filterLiveStreamItemsForActiveTurn(
            streamTools: stream.tools,
            streamDiffs: stream.diffs,
            messages: messages,
            liveTranscriptTurn: liveTranscriptTurn
        )
    }

    private var turns: [AgentConversationTurn] {
        let liveItems = filteredLiveStreamItems
        return AdeckDaemonConversationTurnBuilder.buildTurns(
            messages: messages,
            streamingText: matchingStreamingText,
            streamingActivities: matchingStreamingActivities,
            isRunning: isRunning,
            liveTranscriptTurn: liveTranscriptTurn,
            liveStreamTools: liveItems.tools,
            liveStreamDiffs: liveItems.diffs,
            hydratedToolOutputs: hydratedToolOutputs
        )
    }

    private var contentFingerprint: Int {
        var hasher = Hasher()
        hasher.combine(conversationID)
        hasher.combine(messages.count)
        for msg in messages {
            hasher.combine(msg.id)
            hasher.combine(msg.revision)
            hasher.combine(msg.content.utf8.count)
            hasher.combine(msg.activities.count)
            if let lastAct = msg.activities.last {
                hasher.combine(lastAct.id)
                hasher.combine(lastAct.status)
                hasher.combine(lastAct.input.utf8.count)
            }
            hasher.combine(msg.diffs.count)
            hasher.combine(msg.responseSegments.count)
        }
        if let liveTurn = liveTranscriptTurn {
            hasher.combine(liveTurn.turnID)
            hasher.combine(liveTurn.activities.count)
            hasher.combine(liveTurn.diffs.count)
            hasher.combine(liveTurn.responseSegments.count)
        }
        if let stream = liveStreamState {
            hasher.combine(stream.transcriptPath)
            hasher.combine(stream.revision)
            hasher.combine(stream.tools.count)
            hasher.combine(stream.diffs.count)
            hasher.combine(stream.checklist)
            hasher.combine(stream.checklists)
        }
        hasher.combine(reducedChecklist)
        hasher.combine(hydratedToolOutputs.count)
        if streaming.matches(conversationID: conversationID) {
            hasher.combine(streaming.renderRevision(for: conversationID))
            hasher.combine(streaming.statusText(for: conversationID))
            hasher.combine(streaming.activities(for: conversationID).count)
        }
        hasher.combine(isRunning)
        hasher.combine(isWaitingAttention)
        hasher.combine(palette.isDark)
        hasher.combine(copiedPromptTurnID)
        hasher.combine(materializedImageURLs.count)
        return hasher.finalize()
    }

    private var checklistActivityFingerprint: Int {
        var hasher = Hasher()
        hasher.combine(conversationID)
        let tools = turns.flatMap(\.tools)
        hasher.combine(tools.count)
        for tool in tools {
            hasher.combine(tool.id)
            hasher.combine(tool.name)
            hasher.combine(tool.status)
            hasher.combine(tool.input.utf8.count)
        }
        return hasher.finalize()
    }

    var body: some View {
        transcriptBody
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.canvasBg)
            .background { keyboardShortcutsLayer }
            .task(id: liveStreamTaskKey) {
                await runLiveTranscriptStreamIfNeeded()
            }
            .task(id: checklistActivityFingerprint) {
                let tools = turns.flatMap(\.tools)
                guard !tools.isEmpty else {
                    reducedChecklist = nil
                    return
                }
                let reduced = await AdeckDaemonAgentClient.shared.reduceChecklist(tools: tools)
                guard !Task.isCancelled else { return }
                reducedChecklist = reduced
            }
            .onAppear {
                schedulePromptImagesWarmup()
            }
            .onChange(of: contentFingerprint) { _, _ in
                docRevision &+= 1
                syncFloatingIndicator()
                schedulePromptImagesWarmup()
            }
            .onChange(of: expansionState) { _, _ in
                docRevision &+= 1
            }
            .onChange(of: conversationID) { _, _ in
                expansionState = AgentPreviewExpansionState()
                followBox.state = AgentTranscriptFollowState()
                floatingIndicator = .hidden
                scrollToTurnID = nil
                liveStreamState = nil
                reducedChecklist = nil
                cancelLazyToolFetches()
                hydratedToolOutputs.removeAll()
                imageMaterializeTask?.cancel()
                imageMaterializeTask = nil
                materializedImageURLs.removeAll()
                docRevision &+= 1
                schedulePromptImagesWarmup()
            }
            .onChange(of: messages.count) { oldCount, newCount in
                if !isRunning && messages.last?.role == .assistant {
                    liveStreamState = nil
                }
                handleMessageCountChange(oldCount: oldCount, newCount: newCount)
            }
            .onChange(of: searchQuery) { _, _ in
                activeSearchMatchIndex = 0
                searchScrollToken &+= 1
                syncFloatingIndicator()
            }
            .onChange(of: searchOptions) { _, _ in
                activeSearchMatchIndex = 0
                searchScrollToken &+= 1
            }
            .onDisappear {
                copiedPromptResetTask?.cancel()
                copiedPromptResetTask = nil
                copyToastResetTask?.cancel()
                copyToastResetTask = nil
                copyToastMessage = nil
                programmaticScrollTask?.cancel()
                programmaticScrollTask = nil
                imageMaterializeTask?.cancel()
                imageMaterializeTask = nil
                cancelLazyToolFetches()
                liveStreamState = nil
                reducedChecklist = nil
            }
    }

    private func runLiveTranscriptStreamIfNeeded() async {
        guard isVisible,
              isRunning,
              let agentID = transcriptAgentID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !agentID.isEmpty,
              let targetPath = transcriptPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !targetPath.isEmpty else {
            return
        }
        var retryDelayMs = 1_000
        while !Task.isCancelled && isVisible && isRunning {
            var receivedAny = false
            do {
                let stream = AdeckDaemonAgentClient.shared.streamSessionUpdates(
                    agentID: agentID,
                    path: targetPath,
                    subagentDirectory: nil,
                    includeToolOutput: false
                )
                for try await event in stream {
                    if Task.isCancelled || !isVisible || !isRunning { break }
                    if !receivedAny {
                        receivedAny = true
                        retryDelayMs = 1_000
                    }
                    var nextState = liveStreamState?.transcriptPath == targetPath
                        ? liveStreamState!
                        : AgentSessionDetailLoader.PreloadedStreamState(
                            transcriptPath: targetPath,
                            revision: 0,
                            tools: [],
                            diffs: [],
                            usage: nil,
                            checklist: nil
                        )
                    nextState.apply(event: event)
                    liveStreamState = nextState
                }
            } catch is CancellationError {
                break
            } catch {
                // Retry with bounded exponential backoff while the turn stays live.
            }
            guard !Task.isCancelled && isVisible && isRunning else { break }
            try? await Task.sleep(for: .milliseconds(retryDelayMs))
            retryDelayMs = min(5_000, retryDelayMs * 2)
        }
    }

    private func cancelLazyToolFetches() {
        for task in lazyToolFetchTasks.values {
            task.cancel()
        }
        lazyToolFetchTasks.removeAll()
    }

    private func cachedDocumentEntry() -> (
        turns: [AgentConversationTurn],
        reviewEntries: [ConversationTurnReviewEntry],
        document: WincConversationDocument?
    ) {
        let fingerprint = contentFingerprint
        let statusText = matchingStreamingStatus
        if documentCacheBox.contentFingerprint == fingerprint,
           documentCacheBox.expansionState == expansionState,
           documentCacheBox.workingDirectory == workingDirectory,
           documentCacheBox.runningStatusText == statusText {
            return (documentCacheBox.turns, documentCacheBox.reviewEntries, documentCacheBox.document)
        }
        let builtTurns = turns
        let builtReviewEntries = ConversationTurnReviewEntry.entries(from: builtTurns)
        documentCacheBox.contentFingerprint = fingerprint
        documentCacheBox.expansionState = expansionState
        documentCacheBox.workingDirectory = workingDirectory
        documentCacheBox.runningStatusText = statusText
        documentCacheBox.turns = builtTurns
        documentCacheBox.reviewEntries = builtReviewEntries
        guard !builtTurns.isEmpty else {
            documentCacheBox.document = nil
            return ([], [], nil)
        }
        let resolvedChecklists = AgentSessionConversationBuilder.resolveTurnChecklists(
            turns: builtTurns,
            checklists: liveStreamState?.checklists ?? [],
            fallbackChecklist: liveStreamState?.checklist ?? reducedChecklist
        )
        let doc = AgentSessionConversationBuilder.buildDocument(
            turns: builtTurns,
            hiddenTurnCount: 0,
            isLoadingEarlierTurns: false,
            isSessionRunning: isRunning,
            isSessionWaitingAttention: isWaitingAttention,
            workingDirectory: workingDirectory,
            palette: palette,
            expansionState: expansionState,
            copiedPromptTurnID: copiedPromptTurnID,
            materializedImageURLs: materializedImageURLs,
            runningStatusText: statusText,
            hasLiveComposer: true,
            turnChecklists: resolvedChecklists
        )
        documentCacheBox.document = doc
        return (builtTurns, builtReviewEntries, doc)
    }

    @ViewBuilder
    private var transcriptBody: some View {
        let entry = cachedDocumentEntry()
        VStack(spacing: 0) {
            if isSearchVisible || hasSearchQuery {
                searchToolbar
                Rectangle()
                    .fill(palette.border)
                    .frame(height: 1)
            }

            if entry.turns.isEmpty {
                emptyState
            } else if let convDoc = entry.document {
                wincConversationLayer(
                    for: convDoc,
                    currentTurns: entry.turns,
                    reviewEntries: entry.reviewEntries
                )
            }
        }
    }

    private func wincConversationLayer(
        for convDoc: WincConversationDocument,
        currentTurns: [AgentConversationTurn],
        reviewEntries: [ConversationTurnReviewEntry]
    ) -> some View {
        let activeMatchIdx: Int? = (hasSearchQuery && !nativeSearchHasError && nativeSearchMatchCount > 0)
            ? min(activeSearchMatchIndex, max(0, nativeSearchMatchCount - 1))
            : nil
        let resolvedChecklists = AgentSessionConversationBuilder.resolveTurnChecklists(
            turns: currentTurns,
            checklists: liveStreamState?.checklists ?? [],
            fallbackChecklist: liveStreamState?.checklist ?? reducedChecklist
        )

        return WincConversationView(
            document: convDoc,
            documentRevision: docRevision,
            isDark: palette.isDark,
            fontSize: 13.5,
            searchQuery: trimmedSearchQuery,
            searchOptions: searchOptions,
            activeSearchMatchIndex: activeMatchIdx,
            searchScrollToken: searchScrollToken,
            scrollToBottomToken: scrollToBottomTrigger,
            scrollToTurnID: scrollToTurnID,
            scrollToTurnToken: scrollToTurnToken,
            initialScrollToBottom: !hasSearchQuery,
            isPinnedToBottom: followBox.state.isPinnedToBottom || followBox.state.isProgrammaticScrollInFlight,
            preserveAnchorOnPrepend: false,
            inlineChecklist: nil,
            onScrollMetricsChange: { metrics in
                handleScrollMetrics(metrics)
            },
            onActiveTurnIndexChange: { idx in
                reviewBox.setActiveRenderedIndex(idx)
            },
            onSearchStateChange: { count, hasError in
                handleSearchState(count: count, hasError: hasError)
            },
            onAction: { action in
                handleAction(
                    action,
                    turns: currentTurns,
                    turnChecklists: resolvedChecklists
                )
            },
            contextMenuBuilder: { target, selectedText, selectAll in
                AgentSessionConversationBuilder.buildContextMenu(
                    target: target,
                    selectedText: selectedText,
                    turns: currentTurns,
                    expansionState: expansionState,
                    workingDirectory: workingDirectory,
                    turnChecklists: resolvedChecklists,
                    onSelectAll: selectAll,
                    onAction: { action in
                        handleAction(
                            action,
                            turns: currentTurns,
                            turnChecklists: resolvedChecklists
                        )
                    },
                    onCopyLazyToolOutput: { toolID in
                        copyLazyToolOutput(toolID: toolID, turns: currentTurns)
                    }
                )
            }
        )
        .id(conversationID)
        .overlay(alignment: .leading) {
            ConversationTurnReviewRailOverlay(
                box: reviewBox,
                entries: reviewEntries,
                renderedCount: currentTurns.count,
                palette: palette,
                onSelectTurn: { turnID in
                    followBox.state.unpinForEarlierTurns()
                    syncFloatingIndicator()
                    scrollToTurnID = turnID
                    scrollToTurnToken &+= 1
                },
                onJumpToTop: {
                    if let firstID = currentTurns.first?.id {
                        followBox.state.unpinForEarlierTurns()
                        syncFloatingIndicator()
                        scrollToTurnID = firstID
                        scrollToTurnToken &+= 1
                    }
                },
                onJumpToBottom: {
                    triggerScrollToBottom()
                },
                onToggleSearch: {
                    withAnimation(.easeOut(duration: 0.14)) {
                        if isSearchVisible && !hasSearchQuery {
                            isSearchVisible = false
                        } else {
                            isSearchVisible = true
                            searchFocusTrigger &+= 1
                        }
                    }
                }
            )
        }
        .overlay(alignment: .top) {
            if let copyToastMessage {
                ConversationCopyToastPill(message: copyToastMessage, palette: palette)
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.16), value: copyToastMessage)
        .overlay(alignment: .bottom) {
            if floatingIndicator != .hidden {
                AgentTranscriptFloatingPill(
                    indicator: floatingIndicator,
                    isSessionRunning: isRunning,
                    palette: palette,
                    onTap: {
                        triggerScrollToBottom()
                    }
                )
                .padding(.bottom, 14)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.26, dampingFraction: 0.84), value: floatingIndicator)
    }

    @ViewBuilder
    private var keyboardShortcutsLayer: some View {
        // Only register Cmd+F / Cmd+G shortcuts while the inline Bot view is
        // visible; when warm-cached behind a terminal tab (`isVisible == false`),
        // mounted SwiftUI `.keyboardShortcut` buttons would otherwise swallow
        // the terminal surface's Cmd+F search shortcut.
        if isVisible {
            Group {
                Button("") {
                    withAnimation(.easeOut(duration: 0.14)) {
                        isSearchVisible = true
                        searchFocusTrigger &+= 1
                    }
                }
                .keyboardShortcut("f", modifiers: .command)

                Button("") { selectNextSearchMatch() }
                    .keyboardShortcut("g", modifiers: .command)

                Button("") { selectPreviousSearchMatch() }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
            }
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
    }

    private func handleMessageCountChange(oldCount: Int, newCount: Int) {
        guard newCount > oldCount else { return }
        if messages.last?.role == .user {
            triggerScrollToBottom()
        } else if !followBox.state.isPinnedToBottom {
            let delta = AgentTranscriptUpdateDelta(
                newUserMessageCount: 0,
                newAssistantMessageCount: newCount - oldCount,
                hasLatestTurnActivity: true
            )
            _ = followBox.state.handleIncomingUpdate(delta, isSearchActive: hasSearchQuery)
            syncFloatingIndicator()
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            AdeckDaemonIcon(size: 32, style: .branded)
            Text(emptyTitle)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.textPrimary)
            Text(emptySubtitle)
                .font(.system(size: 12))
                .foregroundStyle(palette.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var searchToolbar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textSecondary)

                TextField(String(localized: "Search preview"), text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textPrimary)
                    .focused($isSearchFieldFocused)
                    .autoFocusOnAppear(
                        $isSearchFieldFocused,
                        enabled: isVisible && searchFocusTrigger > 0,
                        reassertOnReappear: false,
                        trigger: searchFocusTrigger
                    )
                    .onSubmit { selectNextSearchMatch() }
                    .layoutPriority(1)

                AgentSearchOptionButton(
                    label: "Aa",
                    tooltip: "Match Case",
                    isEnabled: $searchOptions.matchCase
                )
                AgentSearchOptionButton(
                    label: "ab",
                    tooltip: "Match Whole Word",
                    showsWholeWordBracket: true,
                    isEnabled: $searchOptions.matchWholeWord
                )
                AgentSearchOptionButton(
                    label: ".*",
                    tooltip: "Use Regular Expression",
                    isEnabled: $searchOptions.useRegularExpression
                )

                if hasSearchQuery, !nativeSearchHasError {
                    if nativeSearchMatchCount > 0 {
                        Text(verbatim: "\(activeSearchPosition) / \(nativeSearchMatchCount)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                            .frame(minWidth: 52, alignment: .trailing)
                    } else {
                        Text(String(localized: "No results"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.textSecondary)
                    }
                }

                Button(action: selectPreviousSearchMatch) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .disabled(nativeSearchMatchCount == 0)
                .help(ShortcutTooltipFormatter.tooltip(String(localized: "Previous Match"), shortcut: "⇧⌘G"))
                .commandShortcutOverlayBadge(
                    "⇧⌘G",
                    style: .overlay,
                    alignment: .top,
                    compact: true,
                    offset: CGSize(width: 0, height: -14),
                    isEnabled: nativeSearchMatchCount > 0
                )

                Button(action: selectNextSearchMatch) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .disabled(nativeSearchMatchCount == 0)
                .help(ShortcutTooltipFormatter.tooltip(String(localized: "Next Match"), shortcut: "⌘G"))
                .commandShortcutOverlayBadge(
                    "⌘G",
                    style: .overlay,
                    alignment: .top,
                    compact: true,
                    offset: CGSize(width: 0, height: -14),
                    isEnabled: nativeSearchMatchCount > 0
                )

                Button {
                    if hasSearchQuery {
                        searchQuery = ""
                    } else {
                        withAnimation(.easeOut(duration: 0.14)) {
                            isSearchVisible = false
                        }
                    }
                } label: {
                    Image(systemName: hasSearchQuery ? "xmark.circle.fill" : "xmark")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textDim)
                }
                .buttonStyle(.plain)
                .help(hasSearchQuery ? String(localized: "Clear Search") : String(localized: "Close Search"))
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(palette.cardBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        nativeSearchHasError ? Color.red.opacity(0.8) : palette.border,
                        lineWidth: 1
                    )
            )
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(palette.headerBg)
    }

    private func handleScrollMetrics(_ raw: WincConversationScrollMetrics) {
        let metrics = AgentTranscriptScrollMetrics(
            contentHeight: raw.contentHeight,
            visibleMaxY: raw.contentOffsetY + raw.viewportHeight,
            visibleHeight: raw.viewportHeight,
            bottomInset: 0
        )
        followBox.state.updateScrollGeometry(metrics, hasCompletedInitialScroll: true)
        syncFloatingIndicator()
    }

    private func handleSearchState(count: Int, hasError: Bool) {
        nativeSearchMatchCount = count
        nativeSearchHasError = hasError
        if count == 0 {
            activeSearchMatchIndex = 0
        } else if activeSearchMatchIndex >= count {
            activeSearchMatchIndex = count - 1
        }
    }

    private func selectNextSearchMatch() {
        guard nativeSearchMatchCount > 0 else { return }
        activeSearchMatchIndex = (activeSearchMatchIndex + 1) % nativeSearchMatchCount
        searchScrollToken &+= 1
    }

    private func selectPreviousSearchMatch() {
        guard nativeSearchMatchCount > 0 else { return }
        activeSearchMatchIndex = (activeSearchMatchIndex - 1 + nativeSearchMatchCount) % nativeSearchMatchCount
        searchScrollToken &+= 1
    }

    private func syncFloatingIndicator() {
        let next = followBox.state.floatingIndicator(
            isSessionRunning: isRunning,
            isSearchActive: hasSearchQuery
        )
        if floatingIndicator != next {
            floatingIndicator = next
        }
    }

    private func triggerScrollToBottom() {
        followBox.state.beginProgrammaticScrollToBottom()
        syncFloatingIndicator()
        programmaticScrollTask?.cancel()
        programmaticScrollTask = Task {
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            followBox.state.finishProgrammaticScrollGrace()
            syncFloatingIndicator()
            programmaticScrollTask = nil
        }
        scrollToBottomTrigger &+= 1
    }

    private func handleAction(
        _ action: WincConversationAction,
        turns: [AgentConversationTurn],
        turnChecklists: [String: AgentSessionChecklist] = [:]
    ) {
        let turnByID = Dictionary(uniqueKeysWithValues: turns.map { ($0.id, $0) })
        switch action {
        case .togglePromptExpand(let turnID):
            if expansionState.expandedPromptTurnIDs.contains(turnID) {
                expansionState.expandedPromptTurnIDs.remove(turnID)
            } else {
                expansionState.expandedPromptTurnIDs.insert(turnID)
            }

        case .steerPrompt:
            break

        case .toggleChecklistCard(let turnID):
            if let checklist = turnChecklists[turnID] {
                expansionState.toggleChecklistExpanded(turnID: turnID, checklist: checklist)
            }

        case .copyChecklistMarkdown(let turnID):
            if let checklist = turnChecklists[turnID] {
                AgentSessionClipboard.copy(checklist.markdownExport())
                flashCopyToast(String(localized: "Copied"))
            }

        case .copyChecklistStep(let turnID, let stepIndex):
            if let checklist = turnChecklists[turnID],
               checklist.steps.indices.contains(stepIndex) {
                AgentSessionClipboard.copy(checklist.steps[stepIndex].title)
                flashCopyToast(String(localized: "Copied"))
            }

        case .copyPrompt(let turnID):
            guard let prompt = turnByID[turnID]?.prompt else { return }
            let hasImages = prompt.imageAttachments.contains { !$0.isVideo }
            if hasImages {
                markPromptCopied(turnID: turnID)
                Task {
                    let outcome = await AdeckImageClipboard.copyPromptMessage(
                        text: prompt.text,
                        attachments: prompt.imageAttachments
                    )
                    switch outcome {
                    case .promptAndImages:
                        flashCopyToast(String(localized: "Copied prompt & images"))
                    case .singleImage:
                        flashCopyToast(String(localized: "Copied image"))
                    case .imagesOnly:
                        flashCopyToast(String(localized: "Copied images"))
                    case .plainText:
                        flashCopyToast(String(localized: "Copied"))
                    case .nothing:
                        break
                    }
                }
            } else if !prompt.text.isEmpty {
                AgentSessionClipboard.copy(prompt.text)
                markPromptCopied(turnID: turnID)
            }

        case .copyPromptTextOnly(let turnID):
            guard let prompt = turnByID[turnID]?.prompt else { return }
            let clean = AdeckImageClipboard.cleanedPromptText(prompt.text)
            let targetText = clean.isEmpty ? prompt.text : clean
            guard !targetText.isEmpty else { return }
            AgentSessionClipboard.copy(targetText)
            markPromptCopied(turnID: turnID)

        case .copyImage(let turnID, let attachmentID):
            guard let attachment = turnByID[turnID]?.prompt?.imageAttachments.first(where: { $0.id == attachmentID }),
                  !attachment.isVideo else { return }
            Task {
                if await AdeckImageClipboard.copyAttachment(attachment) {
                    flashCopyToast(String(localized: "Copied image"))
                }
            }

        case .toggleMessageExpand(let turnID, let blockID):
            let isLast = turnByID[turnID].map { turn in
                CodexTurnTimelineBuilder.build(turn: turn).contains { block in
                    if case .assistantMessage(let id, _, _, let last) = block {
                        return id == blockID && last
                    }
                    return false
                }
            } ?? false
            if expansionState.isMessageExpanded(turnID: turnID, blockID: blockID, isLast: isLast) {
                expansionState.expandedMessageBlockIDs.remove(blockID)
                if isLast {
                    expansionState.expandedResponseTurnIDs.remove(turnID)
                }
            } else {
                expansionState.expandedMessageBlockIDs.insert(blockID)
                if isLast {
                    expansionState.expandedResponseTurnIDs.insert(turnID)
                }
            }

        case .openFile(let path):
            if let onPreviewImages,
               let resolved = AgentMarkdownFileLinker.resolveExistingFileURL(path, workingDirectory: workingDirectory),
               ConversationImageLightboxItem.isSupportedRasterImageURL(resolved) {
                onPreviewImages([.fromFileURL(resolved)], 0)
            } else {
                AgentMarkdownHostActions.handle(.openFile(path), workingDirectory: workingDirectory)
            }

        case .openURL(let url):
            AgentMarkdownHostActions.handle(.openURL(url), workingDirectory: workingDirectory)

        case .copiedText(let text):
            AgentMarkdownHostActions.handle(.copiedText(text), workingDirectory: workingDirectory)

        case .toggleToolGroup(let turnID, let groupID):
            if expansionState.isToolGroupExpanded(turnID: turnID, groupID: groupID) {
                expansionState.expandedToolGroupIDs.remove(groupID)
                expansionState.expandedWorkTurnIDs.remove(turnID)
            } else {
                expansionState.expandedToolGroupIDs.insert(groupID)
            }

        case .toggleToolStep(let turnID, let toolID):
            if expansionState.expandedToolIDs.contains(toolID) {
                expansionState.expandedToolIDs.remove(toolID)
            } else {
                expansionState.expandedToolIDs.insert(toolID)
                hydrateToolOutputIfNeeded(turnID: turnID, toolID: toolID, turns: turns)
            }

        case .openDiff(let turnID, let diffID):
            guard let turn = turnByID[turnID], !turn.mergedDiffs.isEmpty else { return }
            let items = turn.mergedDiffs
            let selected = items.first(where: { $0.id == diffID })?.id ?? items[0].id
            let subsequentByFile = subsequentPatchesByFile(afterTurnID: turnID, in: turns)
            DiffReviewWindowController.shared.present(
                sourceTitle: String(localized: "Agent code changes"),
                entries: items.map { diff in
                    let key = AgentCodeDiff.normalizedMergeKey(for: diff.filePath)
                    return diff.diffReviewEntry(
                        workingDirectory: workingDirectory,
                        remoteEndpoint: nil,
                        subsequentPatches: subsequentByFile[key] ?? []
                    )
                },
                selectedID: selected,
                initialSearchQuery: trimmedSearchQuery,
                initialSearchOptions: searchOptions,
                over: NSApp.currentEvent?.window ?? NSApp.keyWindow
            )

        case .toggleDiffCard(let turnID):
            if expansionState.expandedDiffCardTurnIDs.contains(turnID) {
                expansionState.expandedDiffCardTurnIDs.remove(turnID)
            } else {
                expansionState.expandedDiffCardTurnIDs.insert(turnID)
            }

        case .toggleSubagentsCard(let turnID):
            if expansionState.expandedSubagentsCardTurnIDs.contains(turnID) {
                expansionState.expandedSubagentsCardTurnIDs.remove(turnID)
            } else {
                expansionState.expandedSubagentsCardTurnIDs.insert(turnID)
            }

        case .openImage(let turnID, let attachmentID):
            guard let promptAttachments = turnByID[turnID]?.prompt?.imageAttachments,
                  let attachment = promptAttachments.first(where: { $0.id == attachmentID }) else { return }
            if attachment.isVideo, let fileURL = attachment.fileURL {
                AgentMarkdownHostActions.presentFilePreview(fileURL)
                return
            }
            let imageAttachments = promptAttachments.filter { !$0.isVideo }
            let items = imageAttachments.map { item in
                let key = AgentSessionConversationBuilder.imageKey(turnID: turnID, attachmentID: item.id)
                return ConversationImageLightboxItem(
                    id: "\(turnID):\(item.id)",
                    title: item.fileURL?.lastPathComponent ?? String(
                        format: String(localized: "Pasted image %lld"),
                        Int64(item.ordinal)
                    ),
                    ordinal: item.ordinal,
                    attachment: item,
                    fileURL: item.fileURL,
                    fallbackThumbnailURL: materializedImageURLs[key],
                    supportsAnnotate: true
                )
            }
            let selectedIndex = imageAttachments.firstIndex(where: { $0.id == attachmentID }) ?? 0
            if let onPreviewImages {
                onPreviewImages(items, selectedIndex)
            } else if let fileURL = attachment.fileURL {
                AgentMarkdownHostActions.presentFilePreview(fileURL)
            }

        case .annotateImage(let turnID, let attachmentID):
            guard let attachment = turnByID[turnID]?.prompt?.imageAttachments.first(where: { $0.id == attachmentID }),
                  !attachment.isVideo else { return }
            Task {
                guard let loaded = await AgentPromptImageThumbnailLoader.thumbnail(
                    for: attachment,
                    maxPixelSize: 2_048
                ) else { return }
                await MainActor.run {
                    Self.presentAnnotationWindow(for: loaded.image)
                }
            }

        case .loadEarlier, .openSubagent, .openSubagentDiff, .openTurnSubagentsDiff:
            break
        }
    }

    private func subsequentPatchesByFile(
        afterTurnID turnID: String,
        in turns: [AgentConversationTurn]
    ) -> [String: [String]] {
        guard let turnIndex = turns.firstIndex(where: { $0.id == turnID }),
              turnIndex + 1 < turns.count else {
            return [:]
        }
        var result: [String: [String]] = [:]
        for laterTurn in turns[(turnIndex + 1)...] {
            for diff in laterTurn.diffs where !diff.patch.isEmpty {
                let key = AgentCodeDiff.normalizedMergeKey(for: diff.filePath)
                result[key, default: []].append(diff.patch)
            }
        }
        return result
    }

    private func hydrateToolOutputIfNeeded(
        turnID: String,
        toolID: String,
        turns: [AgentConversationTurn]
    ) {
        guard let agentID = transcriptAgentID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !agentID.isEmpty,
              let path = transcriptPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return }
        let rawID = AdeckDaemonConversationTurnBuilder.rawActivityID(forToolID: toolID, turnID: turnID)
        guard hydratedToolOutputs[toolID] == nil,
              hydratedToolOutputs[rawID] == nil,
              lazyToolFetchTasks[rawID] == nil else { return }
        guard let existing = turns.lazy.flatMap(\.tools).first(where: { $0.id == toolID }),
              existing.output == nil,
              existing.hasOutput else { return }

        let targetConversationID = conversationID
        lazyToolFetchTasks[rawID] = Task {
            defer { lazyToolFetchTasks.removeValue(forKey: rawID) }
            guard let fetched = try? await AdeckDaemonAgentClient.shared.fetchToolOutput(
                agentID: agentID,
                path: path,
                toolID: rawID
            ),
            !Task.isCancelled,
            isVisible,
            conversationID == targetConversationID,
            let output = fetched.output else { return }

            hydratedToolOutputs[rawID] = output
            docRevision &+= 1
        }
    }

    private func copyLazyToolOutput(
        toolID: String,
        turns: [AgentConversationTurn]
    ) {
        if let tool = turns.lazy.flatMap(\.tools).first(where: { $0.id == toolID }) {
            if let existing = tool.output, !existing.isEmpty {
                AgentSessionClipboard.copy(existing)
                flashCopyToast(String(localized: "Copied"))
                return
            }
            let rawID = AdeckDaemonConversationTurnBuilder.rawActivityID(
                forToolID: toolID,
                turnID: tool.turnID ?? ""
            )
            if let cached = hydratedToolOutputs[toolID] ?? hydratedToolOutputs[rawID], !cached.isEmpty {
                AgentSessionClipboard.copy(cached)
                flashCopyToast(String(localized: "Copied"))
                return
            }
            guard let agentID = transcriptAgentID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !agentID.isEmpty,
                  let path = transcriptPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !path.isEmpty else { return }
            let targetConversationID = conversationID
            Task {
                guard let fetched = try? await AdeckDaemonAgentClient.shared.fetchToolOutput(
                    agentID: agentID,
                    path: path,
                    toolID: rawID
                ),
                let output = fetched.output,
                !output.isEmpty else { return }
                AgentSessionClipboard.copy(output)
                flashCopyToast(String(localized: "Copied"))
                if conversationID == targetConversationID {
                    hydratedToolOutputs[rawID] = output
                    docRevision &+= 1
                }
            }
        }
    }

    private func markPromptCopied(turnID: String) {
        copiedPromptTurnID = turnID
        copiedPromptResetTask?.cancel()
        copiedPromptResetTask = Task {
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            if copiedPromptTurnID == turnID {
                copiedPromptTurnID = nil
            }
        }
    }

    private func flashCopyToast(_ message: String) {
        copyToastMessage = message
        copyToastResetTask?.cancel()
        copyToastResetTask = Task {
            try? await Task.sleep(for: .milliseconds(1400))
            guard !Task.isCancelled else { return }
            copyToastMessage = nil
        }
    }

    private func schedulePromptImagesWarmup() {
        let currentTurns = turns
        var pending: [(key: String, attachment: ConversationImageAttachment, displayName: String)] = []
        for turn in currentTurns {
            guard let attachments = turn.prompt?.imageAttachments, !attachments.isEmpty else { continue }
            for att in attachments {
                let key = AgentSessionConversationBuilder.imageKey(turnID: turn.id, attachmentID: att.id)
                if materializedImageURLs[key] == nil {
                    let displayName = att.fileURL?.lastPathComponent ?? String(
                        format: String(localized: "Pasted image %lld"),
                        Int64(att.ordinal)
                    )
                    pending.append((key: key, attachment: att, displayName: displayName))
                }
            }
        }
        guard !pending.isEmpty else { return }
        imageMaterializeTask?.cancel()
        imageMaterializeTask = Task {
            var resolved: [String: URL] = [:]
            for item in pending {
                guard !Task.isCancelled else { return }
                if let url = await AgentPromptImageMaterializer.shared.thumbnailFileURL(
                    for: item.attachment,
                    displayName: item.displayName
                ) {
                    resolved[item.key] = url
                }
            }
            guard !Task.isCancelled, !resolved.isEmpty else { return }
            for (k, v) in resolved {
                materializedImageURLs[k] = v
            }
            docRevision &+= 1
        }
    }

    static func presentAnnotationWindow(for image: NSImage) {
        let sheet = ImagePinAnnotationSheet(initialImage: image) { savedURL, annotations in
            let formatted = ImagePinAnnotationPromptFormatter.format(
                imagePath: savedURL.path,
                annotations: annotations
            )
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(formatted, forType: .string)
        }
        let hosting = NSHostingController(rootView: sheet)
        let window = NSWindow(contentViewController: hosting)
        window.title = String(localized: "Annotate Image")
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(NSSize(width: 860, height: 560))
        window.center()
        window.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Unified Codex-Style AdeckDaemon Composer

/// Bottom composer reusing `AgentComposerBaseView` directly so Bot / AdeckDaemon
/// sessions and AgentSession composers share one canonical implementation for
/// text input, attachments, clipboard paste, drag-drop, pin annotations, `@`
/// workspace file completions, skills autocomplete & picker, searchable model
/// picker + custom model input, reasoning effort selector, permission mode
/// selector, follow-up queueing while busy, per-session draft persistence,
/// prompt history, and feedback banners.
struct AdeckDaemonComposerView: View {
    let conversationID: String
    let workingDirectory: String
    let isRunning: Bool
    let isDaemonRunning: Bool
    let isTerminalShown: Bool
    let palette: CodexThreadPalette
    var bot: VaultAgentProfile? = nil
    var botTitle: String? = nil
    let onSend: (String, AdeckDaemonTurnExecutionOverrides) -> Void
    let onStop: () -> Void
    var onToggleTerminal: (() -> Void)? = nil
    var onPreviewImages: (([ConversationImageLightboxItem], Int) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var settings = AdeckDaemonSettings.shared
    @ObservedObject private var adeckDaemonStore = AdeckDaemonStore.shared
    @ObservedObject private var streaming = AdeckDaemonStore.shared.streamingBuffer
    @ObservedObject private var sessionStore = AgentComposerSessionStateStore.shared
    @StateObject private var composer = AgentComposerController()

    @State private var draftText: String = ""
    @State private var showEnginePopover = false
    @State private var showModelPopover = false
    @State private var isShowingCustomModelInput = false
    @State private var customModelDraft = ""
    @State private var customModelFocusTrigger = 0
    @State private var isShowingSkillsPicker = false
    @State private var skillSearchQuery = ""
    @State private var availableSkills: [ALSkill] = []
    @State private var isLoadingSkills = false
    @State private var hasLoadedSkills = false
    @State private var skillsLoadTask: Task<Void, Never>?
    @State private var autoFlushQueueTask: Task<Void, Never>?
    @State private var optimisticBot: VaultAgentProfile?
    @FocusState private var isCustomModelFocused: Bool
    @FocusState private var isSkillSearchFocused: Bool

    private static let historyAgentKey = "adeck-daemon"
    private static let fullAccessAmber = Color(red: 0.90, green: 0.68, blue: 0.16)

    private var effectiveBot: VaultAgentProfile? {
        if let optimisticBot, optimisticBot.id == bot?.id {
            return optimisticBot
        }
        return bot
    }

    private var effectiveExecution: AdeckDaemonSettings.EffectiveExecutionSettings {
        settings.effectiveExecutionSettings(for: effectiveBot)
    }

    private var currentAgent: ALAgent {
        effectiveExecution.agent
    }

    private var currentCatalog: AgentLiveModelCatalogSnapshot {
        settings.detectedCatalog(for: currentAgent)
    }

    private var currentModelID: String {
        effectiveExecution.modelID
    }

    private var currentEffort: AdeckDaemonReasoningEffort? {
        effectiveExecution.reasoningEffort
    }

    private var currentPermissionMode: AgentLivePermissionMode {
        effectiveExecution.permissionMode
    }

    private var availableEffortOptions: [AdeckDaemonReasoningEffort] {
        if currentAgent.kind == .cursor, currentModelID.isEmpty {
            return []
        }
        return AdeckDaemonSettings.supportedReasoningEfforts(
            for: currentAgent,
            modelID: currentModelID.isEmpty ? nil : currentModelID,
            catalog: currentCatalog
        )
    }

    private var selectablePermissionModes: [AgentLivePermissionMode] {
        AdeckDaemonSettings.selectablePermissionModes(for: currentAgent)
    }

    private var effectiveSkillPrefix: String? {
        AgentComposerCapabilities.forAgent(currentAgent.id).skillPrefix
    }

    private var queuedMessages: [AgentComposerQueuedItem] {
        sessionStore.state(agentID: Self.historyAgentKey, sessionID: conversationID).queuedMessages
    }

    private var canSubmitDraft: Bool {
        composer.hasSubmittableContent(draftText: draftText)
    }

    private var modelDisplayLabel: String {
        currentModelID.isEmpty
            ? settings.defaultModelPlaceholder(for: currentAgent)
            : settings.modelDisplayName(for: currentModelID, agent: currentAgent)
    }

    private var currentOverrides: AdeckDaemonTurnExecutionOverrides {
        AdeckDaemonTurnExecutionOverrides(
            coordinatorCLI: currentAgent.id,
            model: currentModelID,
            reasoningEffort: currentEffort?.rawValue ?? "",
            permissionMode: currentPermissionMode.rawValue
        )
    }

    private var contextSnapshot: AgentContextSnapshot {
        let usage = adeckDaemonStore.tokenUsage(forConversationID: conversationID)
        let configuredModel = currentModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackModelID = configuredModel.isEmpty ? nil : configuredModel
        let displayModel = usage?.shortModel ?? modelDisplayLabel
        return AgentContextSnapshot.build(
            usage: usage,
            activeModelID: fallbackModelID,
            activeModelDisplayName: displayModel
        )
    }

    private var composerPlaceholder: String {
        if isRunning {
            return String(localized: "Queue a follow-up… (Enter to queue)")
        }
        if let botTitle, !botTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(format: String(localized: "Message %@… (@ files, ⌘V paste image)"), botTitle)
        }
        return String(localized: "Message Bot… (@ files, ⌘V paste image)")
    }

    var body: some View {
        AgentComposerBaseView(
            controller: composer,
            agentID: Self.historyAgentKey,
            sessionID: conversationID,
            workingDirectory: workingDirectory.isEmpty ? nil : workingDirectory,
            placeholder: composerPlaceholder,
            palette: palette,
            outerBackground: palette.canvasBg,
            outerPadding: EdgeInsets(top: 10, leading: 20, bottom: 16, trailing: 20),
            isInteractiveInputMounted: true,
            persistsDraft: true,
            autoFocusOnSessionChange: true,
            allowSlashCommands: false,
            skillPrefix: effectiveSkillPrefix,
            availableSkills: availableSkills,
            availableBots: adeckDaemonStore.bots
                .filter { $0.enabled && $0.deletedAt == nil }
                .map(AgentComposerBotMention.init(profile:)),
            onNeedSkills: {
                if !hasLoadedSkills {
                    loadSkillsAsync(forceRefresh: false)
                }
            },
            onNeedBots: {
                adeckDaemonStore.refreshBots()
            },
            onPreviewImages: onPreviewImages,
            draftText: $draftText,
            onSubmit: { _ in
                triggerSubmit()
            },
            topContent: {
                if isShowingCustomModelInput {
                    customModelInputRow
                }

                if !queuedMessages.isEmpty {
                    queuedMessagesTray
                        .transition(.opacity)
                }
            },
            leadingControls: {
                engineMenuButton
                modelPickerButton
                if !availableEffortOptions.isEmpty {
                    effortPickerMenu
                }
                if !selectablePermissionModes.isEmpty {
                    permissionModeMenu
                }
                if effectiveSkillPrefix != nil {
                    skillsPickerButton
                }
            },
            trailingControls: {
                AgentContextRingButton(
                    snapshot: contextSnapshot,
                    palette: palette,
                    isBusy: isRunning,
                    compactCommand: nil,
                    onCompact: nil
                )

                if let onToggleTerminal {
                    Button(action: onToggleTerminal) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(isDaemonRunning ? Color.green : Color.orange)
                                .frame(width: 6.5, height: 6.5)
                            Image(systemName: "terminal")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(isTerminalShown ? AdeckHighlight.foreground(for: colorScheme) : palette.textSecondary)
                        .padding(.horizontal, 7)
                        .frame(height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isTerminalShown ? AdeckHighlight.softFill(for: colorScheme) : palette.hoverBg.opacity(0.65))
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isTerminalShown ? String(localized: "Hide Worker Terminal") : String(localized: "View Worker Terminal"))
                }

                if isRunning {
                    Button(action: onStop) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(Color.red.opacity(0.85)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Stop current generation"))
                    .accessibilityIdentifier("bot-composer-stop-button")
                }

                Button(action: triggerSubmit) {
                    Image(systemName: isRunning ? "clock.arrow.circlepath" : "arrow.up")
                        .font(.system(size: isRunning ? 11.5 : 12, weight: .bold))
                        .foregroundStyle(canSubmitDraft ? (palette.isDark ? Color.black : Color.white) : palette.textDim)
                        .frame(width: 26, height: 26)
                        .background(
                            Circle().fill(
                                canSubmitDraft
                                    ? (palette.isDark ? Color.white : Color.primary)
                                    : palette.hoverBg
                            )
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canSubmitDraft)
                .help(
                    isRunning
                        ? ShortcutTooltipFormatter.tooltip(String(localized: "Queue follow-up"), shortcut: "Enter")
                        : ShortcutTooltipFormatter.tooltip(String(localized: "Send"), shortcut: "Enter")
                )
                .accessibilityIdentifier("bot-composer-send-button")
            }
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("bot-composer-container")
        .onAppear {
            draftText = sessionStore.state(agentID: Self.historyAgentKey, sessionID: conversationID).draftText
            settings.refreshDetectedModels(for: currentAgent)
            if effectiveSkillPrefix != nil {
                loadSkillsAsync(forceRefresh: false)
            }
        }
        .onChange(of: conversationID) { _, nextID in
            draftText = sessionStore.state(agentID: Self.historyAgentKey, sessionID: nextID).draftText
            isShowingCustomModelInput = false
        }
        .onChange(of: bot) { _, updated in
            if optimisticBot?.id != updated?.id || optimisticBot == updated {
                optimisticBot = nil
            }
            settings.refreshDetectedModels(for: currentAgent)
        }
        .onChange(of: currentAgent.id) { _, _ in
            settings.refreshDetectedModels(for: currentAgent)
            if effectiveSkillPrefix != nil, !hasLoadedSkills {
                loadSkillsAsync(forceRefresh: false)
            }
        }
        .onChange(of: isRunning) { oldRunning, newRunning in
            if oldRunning && !newRunning {
                scheduleAutoFlushQueueIfIdle()
            }
        }
        .onDisappear {
            skillsLoadTask?.cancel()
            skillsLoadTask = nil
            autoFlushQueueTask?.cancel()
            autoFlushQueueTask = nil
        }
    }

    // MARK: - Custom Model & Follow-Up Queue Rows

    private var customModelInputRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .font(.system(size: 10.5))
                .foregroundStyle(palette.textSecondary)
            TextField(
                String(localized: "Model ID (e.g. sonnet, gpt-5.4, gemini-4-neon)"),
                text: $customModelDraft
            )
            .textFieldStyle(.plain)
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(palette.textPrimary)
            .focused($isCustomModelFocused)
            .autoFocusOnAppear($isCustomModelFocused, trigger: customModelFocusTrigger)
            .onSubmit { applyCustomModel() }

            Button(String(localized: "Apply")) {
                applyCustomModel()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))

            Button {
                withAnimation(.easeOut(duration: 0.14)) {
                    isShowingCustomModelInput = false
                    customModelDraft = ""
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.textDim)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    private var queuedMessagesTray: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                Text(String(
                    format: String(localized: "Queued (%lld) · sends automatically when idle"),
                    Int64(queuedMessages.count)
                ))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(palette.textSecondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)

            ForEach(queuedMessages) { item in
                HStack(spacing: 7) {
                    Text(item.previewLine)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !item.attachments.isEmpty {
                        Text("+\(item.attachments.count)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(AdeckHighlight.softFill(for: colorScheme)))
                    }
                    Spacer(minLength: 4)
                    Button {
                        editQueuedItem(item)
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Edit in composer"))

                    Button {
                        _ = sessionStore.removeQueued(
                            id: item.id,
                            agentID: Self.historyAgentKey,
                            sessionID: conversationID
                        )
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Remove queued message"))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(palette.cardBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(palette.border, lineWidth: 1)
                )
            }
        }
    }

    // MARK: - Leading Controls

    private var engineMenuButton: some View {
        Button {
            showEnginePopover.toggle()
        } label: {
            HStack(spacing: 5) {
                AgentBrandIcon(source: currentAgent.id, size: 12)
                Text(currentAgent.displayName)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(palette.textDim)
            }
            .foregroundStyle(palette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(palette.hoverBg.opacity(0.65))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(String(localized: "Engine"))
        .accessibilityIdentifier("bot-composer-engine-button")
        .popover(isPresented: $showEnginePopover, arrowEdge: .top) {
            AdeckDaemonEnginePickerPopover(
                selectedEngineID: currentAgent.id,
                onSelect: { engineID in
                    selectEngine(engineID)
                    showEnginePopover = false
                }
            )
        }
    }

    private var modelPickerButton: some View {
        Button {
            settings.refreshDetectedModels(for: currentAgent)
            showModelPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                Text(modelDisplayLabel)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 155, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(palette.textDim)
            }
            .foregroundStyle(palette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(palette.hoverBg.opacity(0.65))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(String(localized: "Select model"))
        .accessibilityIdentifier("bot-composer-model-button")
        .popover(isPresented: $showModelPopover, arrowEdge: .top) {
            AdeckDaemonModelPickerPopover(
                agent: currentAgent,
                catalog: currentCatalog,
                selectedModelID: currentModelID,
                onSelect: { modelID in
                    selectModel(modelID)
                    showModelPopover = false
                },
                onRefresh: {
                    settings.refreshDetectedModels(for: currentAgent)
                },
                onCustomModel: {
                    showModelPopover = false
                    customModelDraft = currentModelID
                    withAnimation(.easeOut(duration: 0.14)) {
                        isShowingCustomModelInput = true
                    }
                    customModelFocusTrigger &+= 1
                }
            )
        }
    }

    private var effortPickerMenu: some View {
        let options = availableEffortOptions
        let active = currentEffort.flatMap { options.contains($0) ? $0 : nil }
            ?? (options.contains(.high) ? .high : options.first)
        return Menu {
            ForEach(options) { effort in
                Button {
                    selectEffort(effort)
                } label: {
                    if active == effort {
                        Label(effort.localizedTitle, systemImage: "checkmark")
                    } else {
                        Text(effort.localizedTitle)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.system(size: 10.5))
                Text(active?.localizedTitle ?? AdeckDaemonReasoningEffort.high.localizedTitle)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(palette.textDim)
            }
            .foregroundStyle(palette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(palette.hoverBg.opacity(0.65))
            )
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Reasoning effort"))
        .accessibilityIdentifier("bot-composer-effort-button")
    }

    private var permissionModeMenu: some View {
        let mode = currentPermissionMode
        let fgColor: Color = {
            if mode.isWarningTint {
                return Self.fullAccessAmber
            }
            if mode == .plan || mode == .acceptEdits {
                return AdeckHighlight.foreground(for: colorScheme)
            }
            return palette.textSecondary
        }()
        let bgColor: Color = {
            if mode.isWarningTint {
                return Self.fullAccessAmber.opacity(palette.isDark ? 0.14 : 0.12)
            }
            if mode == .plan || mode == .acceptEdits {
                return AdeckHighlight.softFill(for: colorScheme)
            }
            return palette.hoverBg.opacity(0.65)
        }()

        return Menu {
            ForEach(selectablePermissionModes) { option in
                Button {
                    selectPermissionMode(option)
                } label: {
                    if option == mode {
                        Label(option.localizedTitle, systemImage: "checkmark")
                    } else {
                        Label(option.localizedTitle, systemImage: option.iconName)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: mode.iconName)
                    .font(.system(size: 10.5, weight: mode == .defaultMode ? .medium : .semibold))
                Text(mode.localizedTitle)
                    .font(.system(size: 11, weight: mode == .defaultMode ? .medium : .semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(mode.isWarningTint ? Self.fullAccessAmber.opacity(0.8) : palette.textDim)
            }
            .foregroundStyle(fgColor)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(bgColor)
            )
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Permission mode"))
        .accessibilityIdentifier("bot-composer-permission-button")
    }

    private var skillsPickerButton: some View {
        Button {
            skillSearchQuery = ""
            if let cached = ALSkillCatalog.cached(workspace: workingDirectory.isEmpty ? nil : workingDirectory) {
                availableSkills = cached
                hasLoadedSkills = true
            }
            isShowingSkillsPicker.toggle()
            if isShowingSkillsPicker {
                loadSkillsAsync(forceRefresh: true)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "puzzlepiece.extension")
                    .font(.system(size: 10, weight: .medium))
                Text(String(localized: "Skills"))
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .opacity(0.75)
            }
            .foregroundStyle(palette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(palette.hoverBg.opacity(0.65))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(String(localized: "Insert a skill"))
        .accessibilityIdentifier("bot-composer-skills-button")
        .popover(isPresented: $isShowingSkillsPicker, arrowEdge: .top) {
            skillsPickerPopover
        }
    }

    private var skillsPickerPopover: some View {
        let query = skillSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = availableSkills.filter { skill in
            guard !query.isEmpty else { return true }
            return skill.name.lowercased().contains(query)
                || skill.description.lowercased().contains(query)
        }
        let workspaceSkills = filtered.filter { $0.scope == "workspace" }
        let globalSkills = filtered.filter { $0.scope != "workspace" }
        let prefix = effectiveSkillPrefix ?? "/"
        let showLoadingState = (!hasLoadedSkills || isLoadingSkills) && availableSkills.isEmpty

        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField(String(localized: "Search skills…"), text: $skillSearchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($isSkillSearchFocused)
                    .autoFocusOnAppear($isSkillSearchFocused)
                if !skillSearchQuery.isEmpty {
                    Button {
                        skillSearchQuery = ""
                        isSkillSearchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider()

            if showLoadingState {
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(String(localized: "Loading skills…"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        if !workspaceSkills.isEmpty {
                            Text("\(String(localized: "Workspace Skills")) (\(workspaceSkills.count))")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.top, 6)
                                .padding(.bottom, 2)
                            ForEach(workspaceSkills) { skill in
                                skillPickerRow(skill: skill, prefix: prefix)
                            }
                        }

                        if !globalSkills.isEmpty {
                            Text("\(String(localized: "Global Skills")) (\(globalSkills.count))")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.top, 6)
                                .padding(.bottom, 2)
                            ForEach(globalSkills) { skill in
                                skillPickerRow(skill: skill, prefix: prefix)
                            }
                        }

                        if workspaceSkills.isEmpty && globalSkills.isEmpty {
                            Text(String(localized: "No matching skills"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 18)
                        }
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 6)
                }
                .frame(maxHeight: 300)
            }
        }
        .frame(width: 320)
    }

    private func skillPickerRow(skill: ALSkill, prefix: String) -> some View {
        let token = "\(prefix)\(skill.name)"
        return Button {
            insertSkill(skill, prefix: prefix)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(token)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if !skill.description.isEmpty {
                    Text(skill.description)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Actions

    private func mutateBotIfOverridden(_ transform: (inout VaultAgentProfile) -> Bool) {
        guard var target = effectiveBot else { return }
        guard transform(&target) else { return }
        optimisticBot = target
        Task {
            _ = try? await adeckDaemonStore.saveBot(target)
        }
    }

    private func selectEngine(_ engineID: String) {
        let nextAgent = VisualAgentPreferences.catalogAgent(forAnyID: engineID)
            ?? ALAgentCatalog.agent(id: engineID)
            ?? ALAgentCatalog.claude
        if let existing = effectiveBot, existing.defaultExecutor?.isEmpty == false {
            mutateBotIfOverridden { profile in
                profile.defaultExecutor = nextAgent.id
                profile.defaultModel = nil
                profile.defaultReasoningEffort = nil
                let allowed = AdeckDaemonSettings.selectablePermissionModes(for: nextAgent)
                if let pm = AgentLivePermissionMode(rawModeValue: profile.defaultPermissionMode),
                   !allowed.contains(pm) {
                    profile.defaultPermissionMode = nil
                }
                return true
            }
        } else {
            settings.driverEngineID = nextAgent.id
        }
        settings.refreshDetectedModels(for: nextAgent)
    }

    private func selectModel(_ rawModelID: String) {
        let trimmed = rawModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        var cleanedModel = trimmed
        var extractedEffort: AdeckDaemonReasoningEffort?
        if currentAgent.kind == .agy, !trimmed.isEmpty {
            let split = ALAgent.agyModelAndEffort(from: trimmed)
            if !split.modelID.isEmpty {
                cleanedModel = split.modelID
            }
            if let eff = split.effort {
                extractedEffort = AdeckDaemonReasoningEffort(rawValue: eff.rawValue)
            }
        }

        let supportedEfforts = AdeckDaemonSettings.supportedReasoningEfforts(
            for: currentAgent,
            modelID: cleanedModel.isEmpty ? nil : cleanedModel,
            catalog: currentCatalog
        )

        if let existing = effectiveBot,
           (existing.defaultModel?.isEmpty == false || existing.defaultExecutor?.isEmpty == false) {
            mutateBotIfOverridden { profile in
                profile.defaultModel = cleanedModel.isEmpty ? nil : cleanedModel
                if let eff = AdeckDaemonReasoningEffort(rawConfigValue: profile.defaultReasoningEffort),
                   !supportedEfforts.contains(eff) {
                    profile.defaultReasoningEffort = nil
                } else if profile.defaultReasoningEffort == nil,
                          let extractedEffort,
                          supportedEfforts.contains(extractedEffort) {
                    profile.defaultReasoningEffort = extractedEffort.rawValue
                }
                return true
            }
        } else {
            settings.driverModelID = cleanedModel
            if settings.driverReasoningEffort == nil,
               let extractedEffort,
               supportedEfforts.contains(extractedEffort) {
                settings.driverReasoningEffort = extractedEffort
            }
        }
    }

    private func applyCustomModel() {
        let trimmed = customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        selectModel(trimmed)
        withAnimation(.easeOut(duration: 0.14)) {
            isShowingCustomModelInput = false
            customModelDraft = ""
        }
    }

    private func selectEffort(_ effort: AdeckDaemonReasoningEffort) {
        settings.recordLastSelectedReasoningEffort(effort)
        let shouldPersistOnBot = effectiveBot.map {
            $0.defaultReasoningEffort?.isEmpty == false
                || $0.defaultExecutor?.isEmpty == false
                || $0.defaultModel?.isEmpty == false
        } ?? false
        if shouldPersistOnBot {
            mutateBotIfOverridden { profile in
                profile.defaultReasoningEffort = effort.rawValue
                return true
            }
        } else {
            settings.driverReasoningEffort = effort
        }
        composer.showFeedback(
            String(format: String(localized: "Reasoning effort: %@"), effort.localizedTitle)
        )
    }

    private func selectPermissionMode(_ mode: AgentLivePermissionMode) {
        let shouldPersistOnBot = effectiveBot.map {
            $0.defaultPermissionMode?.isEmpty == false
                || $0.defaultExecutor?.isEmpty == false
        } ?? false
        if shouldPersistOnBot {
            mutateBotIfOverridden { profile in
                profile.defaultPermissionMode = mode.rawValue
                return true
            }
        } else {
            settings.driverPermissionMode = mode
        }
        composer.showFeedback(String(
            format: String(localized: "Switched mode: %@"),
            mode.localizedTitle
        ))
    }

    private func loadSkillsAsync(forceRefresh: Bool) {
        let cwd = workingDirectory.isEmpty ? nil : workingDirectory
        if !forceRefresh, let cached = ALSkillCatalog.cached(workspace: cwd) {
            availableSkills = cached
            hasLoadedSkills = true
            isLoadingSkills = false
            return
        }
        skillsLoadTask?.cancel()
        isLoadingSkills = true
        skillsLoadTask = Task { @MainActor in
            let discovered = await Task.detached(priority: .userInitiated) {
                ALSkillCatalog.scanDisk(workspace: cwd)
            }.value
            guard !Task.isCancelled else { return }
            ALSkillCatalog.store(discovered, for: cwd)
            availableSkills = discovered
            hasLoadedSkills = true
            isLoadingSkills = false
        }
    }

    private func insertSkill(_ skill: ALSkill, prefix: String) {
        let token = "\(prefix)\(skill.name)"
        isShowingSkillsPicker = false
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            draftText = "\(token) "
        } else if draftText.hasSuffix(" ") || draftText.hasSuffix("\n") {
            draftText += "\(token) "
        } else {
            draftText += " \(token) "
        }
        composer.requestFocus(caretToEndOf: draftText)
        composer.showFeedback(String(format: String(localized: "Inserted %@"), token))
    }

    private func triggerSubmit() {
        let composed = composer.composePayload(draftText: draftText)
        let trimmed = composed.trimmedText
        guard !trimmed.isEmpty || !composer.attachments.isEmpty else { return }

        if isRunning {
            if sessionStore.enqueueFollowUp(
                text: trimmed,
                attachments: composer.attachments,
                agentID: Self.historyAgentKey,
                sessionID: conversationID
            ) != nil {
                composer.clearDraftAndAttachments(draftText: $draftText)
                composer.showFeedback(String(localized: "Queued follow-up — will send when current turn completes"))
            } else {
                composer.showFeedback(String(localized: "Follow-up queue is full"), isError: true)
            }
            return
        }

        guard !composed.payload.isEmpty else { return }
        composer.recordSentAndClear(trimmedText: trimmed, draftText: $draftText)
        onSend(composed.payload, currentOverrides)
    }

    private func editQueuedItem(_ item: AgentComposerQueuedItem) {
        guard let removed = sessionStore.removeQueued(
            id: item.id,
            agentID: Self.historyAgentKey,
            sessionID: conversationID
        ) else {
            return
        }
        composer.loadDraftAndAttachments(
            text: removed.text,
            attachments: removed.attachments,
            draftText: $draftText
        )
    }

    private func scheduleAutoFlushQueueIfIdle() {
        guard !queuedMessages.isEmpty, !isRunning else { return }
        autoFlushQueueTask?.cancel()
        autoFlushQueueTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(240))
            guard !Task.isCancelled, !isRunning else { return }
            guard let next = sessionStore.popNextQueued(
                agentID: Self.historyAgentKey,
                sessionID: conversationID
            ) else {
                return
            }
            let payload = AgentComposerAttachmentFormatter.composePrompt(
                text: next.text,
                attachments: next.attachments,
                workingDirectory: workingDirectory.isEmpty ? nil : workingDirectory
            )
            guard !payload.isEmpty else { return }
            if !next.text.isEmpty {
                sessionStore.recordSentPrompt(
                    next.text,
                    agentID: Self.historyAgentKey,
                    sessionID: conversationID
                )
            }
            composer.showFeedback(String(localized: "Sent queued follow-up"))
            onSend(payload, currentOverrides)
        }
    }
}

/// Compact popover listing every supported CLI engine with its unified
/// `AgentBrandIcon` so both vector-shape icons (Codex, Cursor, Gemini, Trae,
/// OpenCode) and bitmap icons (Claude, Antigravity) render at crisp, consistent
/// sizes — avoiding AppKit `Menu` label stripping/oversizing.
private struct AdeckDaemonEnginePickerPopover: View {
    let selectedEngineID: String
    let onSelect: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(ALAgentCatalog.all) { agent in
                let isSelected = agent.id == selectedEngineID
                let isHovered = hoveredID == agent.id
                Button {
                    onSelect(agent.id)
                } label: {
                    HStack(spacing: 8) {
                        AgentBrandIcon(source: agent.id, size: 14)
                        Text(agent.displayName)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 12)
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(
                                isSelected
                                    ? AdeckHighlight.softFill(for: colorScheme)
                                    : (isHovered ? Color.primary.opacity(0.07) : Color.clear)
                            )
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    hoveredID = hovering ? agent.id : (hoveredID == agent.id ? nil : hoveredID)
                }
            }
        }
        .padding(6)
        .frame(width: 196)
    }
}

/// Shared Bot header subtitle wrapper rendering the canonical
/// `AgentSessionHeaderSubtitleView` (plain muted summary matching ordinary
/// Agent sessions, without a duplicate clickable header popover). Observes
/// `AdeckDaemonStreamingBuffer` directly so 60fps streaming updates invalidate only
/// this compact subtitle line instead of the full Bot header bar.
struct AdeckDaemonHeaderSubtitleItem: View {
    let conversationID: String
    let sourceLabel: String
    let workspaceName: String?
    let workspaceTooltip: String?
    let lastUpdatedDate: Date?
    let palette: CodexThreadPalette

    @ObservedObject private var store = AdeckDaemonStore.shared
    @ObservedObject private var streaming = AdeckDaemonStore.shared.streamingBuffer

    var body: some View {
        let shortSessionID = conversationID.isEmpty ? nil : String(conversationID.prefix(8))
        let tokenUsage = conversationID.isEmpty
            ? nil
            : store.tokenUsage(forConversationID: conversationID)
        // Touch streaming render revision so live usage updates refresh this line.
        let _ = streaming.usage(for: conversationID)
        AgentSessionHeaderSubtitleView(
            sourceLabel: sourceLabel,
            workspaceName: workspaceName,
            workspaceTooltip: workspaceTooltip,
            shortSessionID: shortSessionID,
            lastUpdatedDate: lastUpdatedDate,
            tokenUsage: tokenUsage,
            palette: palette
        )
    }
}

/// Inline graphical AdeckDaemon session view rendered inside the main Adeck
/// window's center workspace when a AdeckDaemon session is selected in the left rail.
///
/// Uses the exact same `WincConversationView`, `CodexThreadPalette`, `⌘F` search,
/// `AgentTranscriptFloatingPill`, and Codex-style composer as ordinary Agent
/// sessions so interaction is fast, consistent, and zero-overhead.
struct AdeckDaemonInlineSessionView: View {
    let conversationID: String
    var isVisible: Bool = true
    @ObservedObject var ghostty: Ghostty.App
    weak var anchorWindow: NSWindow?
    let hiddenTitlebarTopInset: CGFloat
    let dividerColor: Color

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var terminalTheme = AdeckTerminalTheme.shared
    @Environment(\.ghosttyIsInteractiveResizing) private var isInteractiveResizing
    @ObservedObject private var store = AdeckDaemonStore.shared
    @ObservedObject private var settings = AdeckDaemonSettings.shared
    @ObservedObject private var railStore = AdeckDaemonRailWorkspaceStore.shared
    @ObservedObject private var daemon = AdeckDaemonSupervisor.shared

    @State private var lastMetadataRefreshAt: Date = .distantPast
    @State private var showDebugDrawer = false
    @State private var isSearchVisible = false
    @State private var searchFocusTrigger = 0
    @State private var scrollToBottomTrigger = 0
    @State private var replyingAttentionID: String?
    @State private var attentionReplyDraft = ""
    @State private var steeringDispatchID: String?
    @State private var steerDraft = ""
    @State private var followupDispatchID: String?
    @State private var followupDraft = ""
    @State private var imageLightbox: ConversationImageLightboxState?

    private var palette: CodexThreadPalette {
        CodexThreadPalette.forScheme(colorScheme)
    }

    private var summary: AdeckDaemonConversationSummary? {
        store.sessions.first(where: { $0.id == conversationID })
    }

    private var currentBot: VaultAgentProfile {
        let botID = summary?.effectiveBotID
            ?? store.cachedSnapshot(for: conversationID)?.effectiveBotID
            ?? store.selectedBotID
        return store.resolvedBot(forID: botID)
    }

    private var currentBotChannels: [AdeckDaemonChannel] {
        store.channels(forBotID: currentBot.id)
    }

    private var currentBotSessions: [AdeckDaemonConversationSummary] {
        let owned = store.sessions(forBotID: currentBot.id)
        if owned.contains(where: { $0.id == conversationID }) {
            return owned
        }
        if let summary {
            return [summary] + owned
        }
        return owned
    }

    private var resolvedWorkspacePath: String {
        summary?.effectiveWorkspacePath
            ?? store.launcherWorkspace(for: conversationID)
            ?? currentBot.defaultWorkspace?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? settings.effectiveWorkingDirectoryURL.path
    }

    private var hasLiveWorkerTerminals: Bool {
        let hasSharedChildTabs = (AdeckDaemonWindowController.existingShared?.childTabs ?? [])
            .contains { $0.conversationID == conversationID }
        return hasSharedChildTabs || !store.attachableDispatches(forConversationID: conversationID).isEmpty
    }

    private var terminalTarget: AdeckDaemonInlineTerminalTarget? {
        railStore.terminalTarget(for: conversationID)
    }

    private var sessionAttentions: [AdeckDaemonClient.DaemonAttention] {
        let matched = store.openAttentions(forConversationID: conversationID)
        return matched.isEmpty ? store.openAttentions : matched
    }

    private var activeDispatches: [AdeckDaemonClient.DaemonDispatch] {
        store.dispatches(forConversationID: conversationID)
    }

    var body: some View {
        VStack(spacing: 0) {
            if hiddenTitlebarTopInset > 0 {
                Color.clear
                    .frame(height: hiddenTitlebarTopInset)
            }

            if let banner = store.actionBanner, !banner.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(banner)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.textPrimary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Color.green.opacity(0.10))
                Rectangle().fill(palette.border).frame(height: 1)
            }

            if let pendingUpgrade = daemon.pendingUpgradeRestart {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .foregroundStyle(.orange)
                    Text(
                        String(
                            format: String(
                                localized: "An updated Adeck Daemon is ready and will restart automatically once %lld active Bot task(s) finish."
                            ),
                            Int64(pendingUpgrade.activeWorkCount)
                        )
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.textPrimary)
                    Spacer(minLength: 8)
                    Button(String(localized: "Restart Now")) {
                        Task { await daemon.applyPendingUpgradeNow() }
                    }
                    .controlSize(.small)
                    .help(String(localized: "Immediately restart Adeck Daemon with the new version (interrupts active Bot tasks)."))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Color.orange.opacity(0.10))
                Rectangle().fill(palette.border).frame(height: 1)
            }

            if let interrupted = store.interruptedTurn(forConversationID: conversationID) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "Previous Bot task was interrupted by a service restart"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                        if !interrupted.promptPreview.isEmpty {
                            Text(interrupted.promptPreview)
                                .font(.caption2)
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    Button(String(localized: "Continue")) {
                        store.continueInterruptedTurn(interrupted)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help(String(localized: "Resume this Bot session and ask it to continue the interrupted task."))
                    Button(String(localized: "Dismiss")) {
                        store.dismissInterruptedTurn(interrupted)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.11))
                Rectangle().fill(palette.border).frame(height: 1)
            }

            if let target = terminalTarget {
                SplitView(
                    .horizontal,
                    $railStore.terminalSplitRatio,
                    dividerColor: dividerColor,
                    left: {
                        graphicalConversationPane
                    },
                    right: {
                        AdeckDaemonInlineTerminalPane(
                            conversationID: conversationID,
                            target: target,
                            ghostty: ghostty,
                            anchorWindow: anchorWindow,
                            isInteractiveResizing: isInteractiveResizing
                        )
                    },
                    onEqualize: {
                        railStore.terminalSplitRatio = 0.56
                    }
                )
            } else {
                graphicalConversationPane
            }
        }
        .background(palette.canvasBg)
        .overlay {
            ConversationImageLightboxOverlay(
                state: $imageLightbox,
                isActive: isVisible,
                onOpenInTab: { item in
                    if let url = item.fileURL {
                        AgentMarkdownHostActions.presentFilePreview(url)
                    }
                },
                onAnnotate: { _, image in
                    AdeckDaemonConversationTranscriptView.presentAnnotationWindow(for: image)
                }
            )
        }
        .onAppear {
            guard isVisible else { return }
            refreshInlineMetadataIfStale(forceSessionSelect: true)
        }
        .onChange(of: isVisible) { _, visible in
            guard visible else { return }
            refreshInlineMetadataIfStale(forceSessionSelect: true)
        }
        .onChange(of: conversationID) { _, nextID in
            imageLightbox = nil
            guard isVisible else { return }
            if store.selectedConversationID != nextID {
                store.selectSession(nextID)
            }
            refreshInlineMetadataIfStale(forceSessionSelect: false)
        }
        .sheet(item: Binding(
            get: { store.inspectedDispatch },
            set: { if $0 == nil { store.clearInspectedDispatch() } }
        )) { detail in
            DispatchDetailSheet(
                dispatch: detail,
                onRefresh: { store.inspectDispatch(id: detail.id) },
                onSteer: { msg in store.steerDispatch(id: detail.id, message: msg) },
                onFollowup: { prompt in store.followupDispatch(id: detail.id, prompt: prompt) },
                onCopyAttach: { store.copyDispatchAttachCommand(id: detail.id) },
                onStop: { store.stopDispatch(id: detail.id) }
            )
        }
        .alert(String(localized: "Reply to Worker"), isPresented: Binding(
            get: { replyingAttentionID != nil },
            set: { if !$0 { replyingAttentionID = nil } }
        )) {
            TextField(String(localized: "Answer"), text: $attentionReplyDraft)
            Button(String(localized: "Cancel"), role: .cancel) { replyingAttentionID = nil }
            Button(String(localized: "Send")) {
                if let id = replyingAttentionID {
                    store.resolveAttention(id: id, allow: true, answer: attentionReplyDraft)
                }
                attentionReplyDraft = ""
                replyingAttentionID = nil
            }
        }
        .alert(String(localized: "Steer Worker"), isPresented: Binding(
            get: { steeringDispatchID != nil },
            set: { if !$0 { steeringDispatchID = nil } }
        )) {
            TextField(String(localized: "Guidance message"), text: $steerDraft)
            Button(String(localized: "Cancel"), role: .cancel) { steeringDispatchID = nil }
            Button(String(localized: "Send")) {
                if let id = steeringDispatchID {
                    store.steerDispatch(id: id, message: steerDraft)
                }
                steerDraft = ""
                steeringDispatchID = nil
            }
        }
        .alert(String(localized: "Follow-up Prompt"), isPresented: Binding(
            get: { followupDispatchID != nil },
            set: { if !$0 { followupDispatchID = nil } }
        )) {
            TextField(String(localized: "Follow-up instruction"), text: $followupDraft)
            Button(String(localized: "Cancel"), role: .cancel) { followupDispatchID = nil }
            Button(String(localized: "Send")) {
                if let id = followupDispatchID {
                    store.followupDispatch(id: id, prompt: followupDraft)
                }
                followupDraft = ""
                followupDispatchID = nil
            }
        }
    }

    // MARK: - Throttled Metadata Refresh

    private func presentImageLightbox(
        items: [ConversationImageLightboxItem],
        index: Int
    ) {
        guard let next = ConversationImageLightboxState(items: items, currentIndex: index) else {
            return
        }
        withAnimation(.easeOut(duration: 0.16)) {
            imageLightbox = next
        }
    }

    private func refreshInlineMetadataIfStale(forceSessionSelect: Bool) {
        if forceSessionSelect && store.selectedConversationID != conversationID {
            store.selectSession(conversationID)
        }
        store.refreshUnderlyingCLIMetadataIfNeeded(forConversationID: conversationID)
        let now = Date()
        guard now.timeIntervalSince(lastMetadataRefreshAt) >= 15 else { return }
        lastMetadataRefreshAt = now
        store.ensureWorkingDirectory()
        settings.refreshDetectedModels()
        store.refreshBots()
        store.refreshDaemonChannels()
        store.refreshDispatches()
        store.refreshAttentions()
        store.refreshInterruptedTurns()
    }

    // MARK: - Graphical Conversation Pane

    private var graphicalConversationPane: some View {
        let snap = store.cachedSnapshot(for: conversationID)
        let messages = snap?.messages ?? []
        let isThisRunning = store.isConversationActivelyRunning(conversationID)

        return HStack(spacing: 0) {
            VStack(spacing: 0) {
                headerBar
                Rectangle().fill(palette.border).frame(height: 1)

                botSessionTabStrip
                Rectangle().fill(palette.border).frame(height: 1)

                if !sessionAttentions.isEmpty {
                    attentionsBar
                    Rectangle().fill(palette.border).frame(height: 1)
                }

                if let error = store.errorMessage, !error.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(2)
                        Spacer()
                        Button(String(localized: "Refresh")) {
                            store.refresh()
                        }
                        .controlSize(.mini)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.12))
                    Rectangle().fill(palette.border).frame(height: 1)
                }

                AdeckDaemonConversationTranscriptView(
                    conversationID: conversationID,
                    isVisible: isVisible,
                    messages: messages,
                    workingDirectory: resolvedWorkspacePath,
                    isRunning: isThisRunning,
                    isWaitingAttention: !sessionAttentions.isEmpty,
                    transcriptAgentID: snap?.transcriptAgentID,
                    transcriptPath: snap?.transcriptPath,
                    liveTranscriptTurn: snap?.liveTranscriptTurn,
                    emptyTitle: String(format: String(localized: "%@ Ready"), currentBot.title),
                    emptySubtitle: currentBot.description.isEmpty
                        ? String(localized: "Send a message below to start. Open multiple parallel tabs above to run concurrent conversations with this Bot.")
                        : currentBot.description,
                    palette: palette,
                    isSearchVisible: $isSearchVisible,
                    searchFocusTrigger: $searchFocusTrigger,
                    scrollToBottomTrigger: $scrollToBottomTrigger,
                    onPreviewImages: { items, index in
                        presentImageLightbox(items: items, index: index)
                    }
                )

                AdeckDaemonComposerView(
                    conversationID: conversationID,
                    workingDirectory: resolvedWorkspacePath,
                    isRunning: isThisRunning,
                    isDaemonRunning: daemon.status.isRunning,
                    isTerminalShown: terminalTarget != nil,
                    palette: palette,
                    bot: currentBot,
                    botTitle: currentBot.title,
                    onSend: { payload, overrides in
                        if store.selectedConversationID != conversationID {
                            store.selectSession(conversationID)
                        }
                        store.sendMessage(
                            payload,
                            conversationID: conversationID,
                            agentID: currentBot.id,
                            executionOverrides: overrides
                        )
                        scrollToBottomTrigger &+= 1
                    },
                    onStop: {
                        store.cancelConversationRun(conversationID)
                    },
                    onToggleTerminal: (hasLiveWorkerTerminals || terminalTarget != nil) ? {
                        railStore.toggleTerminal(
                            for: conversationID,
                            in: anchorWindow,
                            adeckDaemonStore: store
                        )
                    } : nil,
                    onPreviewImages: { items, index in
                        presentImageLightbox(items: items, index: index)
                    }
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if settings.debugPanelEnabled && showDebugDrawer {
                Rectangle().fill(palette.border).frame(width: 1)
                AdeckDaemonDebugPanelView(
                    isDockedDrawer: true,
                    currentSessionID: conversationID,
                    onInspectDispatch: { store.inspectDispatch(id: $0) },
                    onSteerDispatch: { id in
                        steerDraft = ""
                        steeringDispatchID = id
                    },
                    onFollowupDispatch: { id in
                        followupDraft = ""
                        followupDispatchID = id
                    },
                    onCopyAttachCommand: { store.copyDispatchAttachCommand(id: $0) },
                    onStopDispatch: { store.stopDispatch(id: $0) },
                    onReplyAttention: { id in
                        attentionReplyDraft = ""
                        replyingAttentionID = id
                    },
                    onResolveAttention: { id, allow in
                        store.resolveAttention(id: id, allow: allow)
                    },
                    onCloseDrawer: {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            showDebugDrawer = false
                        }
                    },
                    onOpenFullScreen: {
                        AdeckDaemonWindowController.shared(ghostty).present(conversationID: conversationID)
                    }
                )
                .frame(minWidth: 300, idealWidth: 340, maxWidth: 400)
            }
        }
    }

    private var headerBar: some View {
        let workspaceName = summary?.workspaceDisplayName
            ?? (resolvedWorkspacePath as NSString).lastPathComponent
        let activeWorkerCount = activeDispatches.filter(\.isActiveState).count
        let botRunningCount = store.activeSessionCount(forBotID: currentBot.id)
        let botHasAttention = !store.openAttentions(forBotID: currentBot.id).isEmpty
        let driverLabel = settings.effectiveDriverSummary(for: currentBot)

        return HStack(spacing: 10) {
            AdeckDaemonBotAvatar(
                bot: currentBot,
                size: 26,
                isRunning: botRunningCount > 0,
                hasAttention: botHasAttention
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Menu {
                        ForEach(store.sortedBots) { bot in
                            Button {
                                railStore.openBotWorkspace(bot, in: anchorWindow, adeckDaemonStore: store)
                            } label: {
                                if bot.id == currentBot.id {
                                    Label(bot.title, systemImage: "checkmark")
                                } else {
                                    Text(bot.title)
                                }
                            }
                        }
                        Divider()
                        Button {
                            railStore.openBotSettings(for: nil, tab: .profile)
                        } label: {
                            Label(String(localized: "Create New Bot…"), systemImage: "plus.circle")
                        }
                        Button {
                            railStore.openBotSettings(for: currentBot, tab: .schedules)
                        } label: {
                            Label(String(localized: "Scheduled Tasks…"), systemImage: "clock.badge.checkmark")
                        }
                        Button {
                            railStore.openBotSettings(for: currentBot, tab: .profile)
                        } label: {
                            Label(String(localized: "Bot Settings & Soul…"), systemImage: "slider.horizontal.3")
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(currentBot.title)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(palette.textDim)
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()

                    if activeWorkerCount > 0 {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 5, height: 5)
                            Text(String(format: String(localized: "%lld workers"), Int64(activeWorkerCount)))
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(palette.textPrimary)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.green.opacity(0.14), in: Capsule())
                    }

                    if !daemon.status.isRunning {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 5, height: 5)
                            Text(String(localized: "Offline"))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Color.orange)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                    }
                }

                let lastUpdatedDate = AdeckDaemonConversationTurnBuilder.parseDate(
                    store.cachedSnapshot(for: conversationID)?.updatedAt
                        ?? summary?.updatedAt
                        ?? summary?.createdAt
                )

                AdeckDaemonHeaderSubtitleItem(
                    conversationID: conversationID,
                    sourceLabel: driverLabel,
                    workspaceName: workspaceName.isEmpty ? nil : workspaceName,
                    workspaceTooltip: resolvedWorkspacePath,
                    lastUpdatedDate: lastUpdatedDate,
                    palette: palette
                )
            }

            Spacer(minLength: 8)

            // Bound Feishu / WeChat / Webhook channel pills + 1-click Bind Channel trigger
            HStack(spacing: 5) {
                ForEach(currentBotChannels.prefix(3)) { channel in
                    Button {
                        railStore.openBotSettings(for: currentBot, tab: .channels)
                    } label: {
                        AdeckDaemonChannelBadgePill(channel: channel, compact: false)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    railStore.openBotSettings(for: currentBot, tab: .channels)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: currentBotChannels.isEmpty ? "paperplane" : "plus")
                            .font(.system(size: 10, weight: .semibold))
                        if currentBotChannels.isEmpty {
                            Text(String(localized: "Bind Channel"))
                                .font(.system(size: 10.5, weight: .medium))
                        }
                    }
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, currentBotChannels.isEmpty ? 8 : 6)
                    .frame(height: 22)
                    .background(
                        Capsule().fill(palette.hoverBg.opacity(0.75))
                    )
                    .overlay(
                        Capsule().strokeBorder(palette.border, lineWidth: 0.75)
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Bind Feishu, WeChat, or Webhook channel to this Bot"))
            }

            let botScheduleCount = store.enabledCronJobCount(forBotID: currentBot.id)
            Button {
                railStore.openBotSettings(for: currentBot, tab: .schedules)
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: "clock.badge.checkmark")
                        .font(.system(size: 11.5, weight: .medium))
                    if botScheduleCount > 0 {
                        Text("\(botScheduleCount)")
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    }
                }
                .foregroundStyle(botScheduleCount > 0 ? AdeckHighlight.foreground(for: colorScheme) : palette.textSecondary)
                .padding(.horizontal, botScheduleCount > 0 ? 7 : 0)
                .frame(minWidth: 26, minHeight: 26, maxHeight: 26)
                .background(
                    Capsule().fill(botScheduleCount > 0 ? AdeckHighlight.softFill(for: colorScheme) : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Scheduled Tasks for this Bot"))

            Button {
                railStore.openBotSettings(for: currentBot, tab: .profile)
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Bot Settings & Soul"))

            Button {
                withAnimation(.easeOut(duration: 0.14)) {
                    if isSearchVisible {
                        isSearchVisible = false
                    } else {
                        isSearchVisible = true
                        searchFocusTrigger &+= 1
                    }
                }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSearchVisible ? palette.textPrimary : palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isSearchVisible ? palette.hoverBg : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(ShortcutTooltipFormatter.tooltip(String(localized: "Toggle Search"), shortcut: "⌘F"))
            .commandShortcutOverlayBadge(
                "⌘F",
                style: .overlay,
                alignment: .bottom,
                compact: true,
                offset: CGSize(width: 0, height: 7)
            )

            AgentSessionCopyMenuButton(
                latestResponseText: store.latestAssistantReply(forConversationID: conversationID),
                fullConversationText: (store.cachedSnapshot(for: conversationID)?.messages.isEmpty == false)
                    ? { store.fullConversationText(forConversationID: conversationID) }
                    : nil,
                sessionID: conversationID,
                resumeCommand: nil,
                workingDirectory: resolvedWorkspacePath,
                isRemote: false,
                transcriptFileURL: store.underlyingCLITranscriptURL(forConversationID: conversationID),
                palette: palette
            )

            if settings.debugPanelEnabled {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showDebugDrawer.toggle()
                    }
                } label: {
                    Image(systemName: showDebugDrawer ? "ladybug.fill" : "ladybug")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(showDebugDrawer ? Color.orange : palette.textSecondary)
                        .frame(width: 26, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(showDebugDrawer ? Color.orange.opacity(0.14) : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Toggle Adeck Daemon Debug Panel"))
            }

            Button {
                AdeckDaemonWindowController.shared(ghostty).present(conversationID: conversationID)
            } label: {
                Image(systemName: "macwindow.on.rectangle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Open in Standalone Window"))

            Button {
                store.refresh()
                store.refreshBots()
                store.refreshDaemonChannels()
                store.refreshDispatches()
                store.refreshAttentions()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Refresh"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(palette.headerBg)
    }

    /// Orca-style horizontal multi-session tab strip for the current Bot, letting
    /// users switch between concurrent conversations and spin up parallel sessions.
    private var botSessionTabStrip: some View {
        let sessions = Array(currentBotSessions.prefix(12))
        let runningCount = store.activeSessionCount(forBotID: currentBot.id)
        let accent = AdeckDaemonBotVisualStyle.accentColor(for: currentBot.id)

        return HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(sessions) { session in
                        let isSelected = session.id == conversationID
                        let isSessionRunning = store.isConversationActivelyRunning(session.id)
                        let hasAttention = !store.openAttentions(forConversationID: session.id).isEmpty

                        Button {
                            railStore.openSession(session.id, in: anchorWindow, adeckDaemonStore: store)
                        } label: {
                            HStack(spacing: 5) {
                                if isSessionRunning {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .scaleEffect(0.62)
                                        .frame(width: 11, height: 11)
                                } else {
                                    Circle()
                                        .fill(
                                            hasAttention
                                                ? Color.orange
                                                : (isSelected ? accent : palette.textDim.opacity(0.6))
                                        )
                                        .frame(width: 5.5, height: 5.5)
                                }

                                if let kind = session.channelKind, session.isExternalChannel {
                                    Image(systemName: AdeckDaemonBotVisualStyle.channelIcon(for: kind))
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(AdeckDaemonBotVisualStyle.channelColor(for: kind))
                                }

                                Text(session.resolvedTitle)
                                    .font(.system(size: 11, weight: (isSelected && session.hasExplicitTitle) ? .semibold : (session.hasExplicitTitle ? .medium : .regular)))
                                    .foregroundStyle(
                                        session.hasExplicitTitle
                                            ? (isSelected ? palette.textPrimary : palette.textSecondary)
                                            : palette.textDim
                                    )
                                    .lineLimit(1)
                                    .frame(maxWidth: 155, alignment: .leading)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4.5)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(isSelected ? palette.cardBg : palette.hoverBg.opacity(0.45))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? accent.opacity(0.45) : palette.border.opacity(0.75),
                                        lineWidth: isSelected ? 1 : 0.75
                                    )
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(session.resolvedTitle)
                        .overlay(
                            TabContextMenuHost(makeMenu: {
                                AdeckDaemonSessionContextMenu.makeSessionMenu(
                                    session: session,
                                    anchorWindow: anchorWindow,
                                    ghostty: ghostty,
                                    adeckDaemonStore: store,
                                    railStore: railStore,
                                    isInActiveList: true
                                )
                            })
                        )
                    }
                }
                .padding(.vertical, 1)
            }

            if runningCount > 1 {
                HStack(spacing: 3) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 5, height: 5)
                    Text(String(format: String(localized: "%lld parallel"), Int64(runningCount)))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.green)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Color.green.opacity(0.12), in: Capsule())
            }

            Button {
                railStore.expandBot(currentBot.id)
                store.createNewSession(agentID: currentBot.id) { createdID in
                    railStore.openSession(createdID, in: anchorWindow, adeckDaemonStore: store)
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                    Text(String(localized: "New Session"))
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(palette.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(palette.hoverBg.opacity(0.65))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(palette.border, lineWidth: 0.75)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Start another concurrent session with this Bot"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(palette.headerBg.opacity(0.75))
    }

    private var attentionsBar: some View {
        VStack(spacing: 6) {
            ForEach(sessionAttentions.prefix(3)) { attention in
                HStack(spacing: 10) {
                    Image(systemName: "hand.raised.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(attention.title)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        if let detail = attention.detail, !detail.isEmpty {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer()
                    Button(String(localized: "Reply")) {
                        attentionReplyDraft = ""
                        replyingAttentionID = attention.id
                    }
                    .controlSize(.small)
                    Button(String(localized: "Deny")) {
                        store.resolveAttention(id: attention.id, allow: false)
                    }
                    .controlSize(.small)
                    Button(String(localized: "Allow")) {
                        store.resolveAttention(id: attention.id, allow: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.10))
            }
        }
    }
}

/// On-demand terminal pane mounted beside the graphical AdeckDaemon session ONLY
/// after the user selects "View Terminal" from the right-click menu.
///
/// Shares AdeckDaemon's internal Agent instances safely:
/// - `childTabs`: mounts the existing live `AdeckDaemonChildTab.surface` directly;
///   hiding detaches it from this view without killing the shared Agent process.
/// - `dispatch`: attaches a lightweight viewer surface to the daemon-managed worker
///   `tmux` session; hiding detaches the client while the worker continues running.
/// - `workspace`: opens a workspace shell fallback, torn down cleanly on hide.
struct AdeckDaemonInlineTerminalPane: View {
    let conversationID: String
    let target: AdeckDaemonInlineTerminalTarget
    @ObservedObject var ghostty: Ghostty.App
    weak var anchorWindow: NSWindow?
    let isInteractiveResizing: Bool

    @ObservedObject private var store = AdeckDaemonStore.shared
    @ObservedObject private var railStore = AdeckDaemonRailWorkspaceStore.shared

    @State private var viewerSurface: Ghostty.SurfaceView?
    @State private var loadedTarget: AdeckDaemonInlineTerminalTarget?
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var loadTask: Task<Void, Never>?

    private var sharedChildTabs: [AdeckDaemonChildTab] {
        (AdeckDaemonWindowController.existingShared?.childTabs ?? [])
            .filter { $0.conversationID == conversationID }
    }

    private var attachableDispatches: [AdeckDaemonClient.DaemonDispatch] {
        store.attachableDispatches(forConversationID: conversationID)
    }

    private var headerTitle: String {
        switch target {
        case .childTabs:
            if let first = sharedChildTabs.first {
                return sharedChildTabs.count > 1
                    ? String(format: String(localized: "Worker Terminals (%lld)"), Int64(sharedChildTabs.count))
                    : first.title
            }
            return String(localized: "Worker Terminal")
        case .dispatch(_, let title):
            return "tmux · \(title)"
        case .workspace(let path, _, _):
            let folder = (path as NSString).lastPathComponent
            return folder.isEmpty ? path : folder
        }
    }

    private var headerSubtitle: String {
        switch target {
        case .childTabs:
            return String(localized: "Shared live Bot worker terminal")
        case .dispatch:
            return String(localized: "Attached to shared Bot worker tmux (hiding will not stop the worker)")
        case .workspace(let path, _, _):
            return path
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            terminalHeaderBar
            Divider()
            terminalContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .onAppear {
            materializeTargetIfNeeded()
        }
        .onChange(of: target) { _, _ in
            materializeTargetIfNeeded()
        }
        .onDisappear {
            teardownViewerSurface()
        }
    }

    private var terminalHeaderBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "terminal")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 1) {
                Text(headerTitle)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(headerSubtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            if attachableDispatches.count > 1 || (!attachableDispatches.isEmpty && !sharedChildTabs.isEmpty) {
                Menu {
                    if !sharedChildTabs.isEmpty {
                        Button(String(localized: "Shared Worker Terminals")) {
                            railStore.showTerminal(
                                for: conversationID,
                                target: .childTabs(conversationID: conversationID),
                                in: anchorWindow
                            )
                        }
                    }
                    ForEach(attachableDispatches) { disp in
                        Button(AdeckDaemonRailWorkspaceStore.dispatchDisplayLabel(disp)) {
                            railStore.showTerminal(
                                for: conversationID,
                                target: .dispatch(
                                    dispatchID: disp.id,
                                    title: AdeckDaemonRailWorkspaceStore.dispatchDisplayLabel(disp)
                                ),
                                in: anchorWindow
                            )
                        }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(String(localized: "Switch Terminal Target"))
            }

            Button {
                railStore.openTerminalInNewProjectTab(
                    for: conversationID,
                    target: target,
                    ghostty: ghostty,
                    anchor: anchorWindow
                )
            } label: {
                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Open Terminal in New Project Tab"))

            Button {
                railStore.hideTerminal(for: conversationID)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Hide Terminal"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
    }

    @ViewBuilder
    private var terminalContent: some View {
        switch target {
        case .childTabs:
            if !sharedChildTabs.isEmpty {
                GeometryReader { geo in
                    let surfaces = sharedChildTabs.map(\.surface)
                    let tree = SplitTree.balancedAdeckDaemonLayout(
                        views: surfaces,
                        availableSize: geo.size
                    )
                    TerminalSplitTreeView(tree: tree, action: { _ in })
                        .environmentObject(ghostty)
                }
            } else {
                emptyTerminalPlaceholder(
                    title: String(localized: "Shared Worker Terminal Ended"),
                    detail: String(localized: "The worker surface is no longer active.")
                )
            }

        case .dispatch, .workspace:
            if let surface = viewerSurface {
                GeometryReader { geo in
                    Ghostty.SurfaceRepresentable(
                        view: surface,
                        size: geo.size,
                        isInteractiveResizing: isInteractiveResizing
                    )
                    .frame(width: geo.size.width, height: geo.size.height)
                }
            } else if isLoading {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(String(localized: "Connecting to terminal…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loadError {
                emptyTerminalPlaceholder(
                    title: String(localized: "Unable to Attach Terminal"),
                    detail: loadError
                )
            } else {
                Color.clear
            }
        }
    }

    private func emptyTerminalPlaceholder(title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "terminal")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text(title)
                .font(.callout.weight(.medium))
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
            Button(String(localized: "Retry")) {
                loadedTarget = nil
                materializeTargetIfNeeded()
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(16)
    }

    private func materializeTargetIfNeeded() {
        guard loadedTarget != target else { return }
        teardownViewerSurface()
        loadedTarget = target
        loadError = nil

        switch target {
        case .childTabs:
            // Shared directly from `AdeckDaemonWindowController.childTabs` — never spawn a duplicate.
            isLoading = false

        case .dispatch(let dispatchID, _):
            guard let app = ghostty.app else {
                loadError = String(localized: "Terminal runtime unavailable.")
                return
            }
            isLoading = true
            loadTask = Task { @MainActor in
                defer { isLoading = false }
                do {
                    let attachCmd = try await AdeckDaemonClient.shared.fetchDispatchAttachCommand(id: dispatchID)
                    guard !Task.isCancelled else { return }
                    var config = Ghostty.SurfaceConfiguration()
                    if let disp = store.dispatches.first(where: { $0.id == dispatchID }),
                       !disp.workspacePath.isEmpty {
                        config.workingDirectory = disp.workspacePath
                    }
                    config.command = attachCmd
                    viewerSurface = Ghostty.SurfaceView(app, baseConfig: config)
                } catch {
                    guard !Task.isCancelled else { return }
                    loadError = error.localizedDescription
                }
            }

        case .workspace(let path, _, _):
            guard let app = ghostty.app else {
                loadError = String(localized: "Terminal runtime unavailable.")
                return
            }
            var config = Ghostty.SurfaceConfiguration()
            config.workingDirectory = path
            viewerSurface = Ghostty.SurfaceView(app, baseConfig: config)
            isLoading = false
        }
    }

    private func teardownViewerSurface() {
        loadTask?.cancel()
        loadTask = nil
        // Releases only the lightweight viewer surface (`tmux attach` client or workspace shell).
        // Shared `AdeckDaemonChildTab` surfaces and daemon `tmux` workers remain untouched.
        viewerSurface = nil
        loadedTarget = nil
        isLoading = false
    }
}

#endif
