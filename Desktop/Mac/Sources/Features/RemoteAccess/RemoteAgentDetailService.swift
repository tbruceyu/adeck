#if os(macOS)
import AdeckHUD
import AdeckCore
import Foundation

enum RemoteAgentDetailService {
    static let defaultLegacyMaxPayloadBytes = 280_000
    static let encryptedChannelMaxPayloadBytes = 1_200_000
    private static let maxPromptChars = 12_000
    private static let maxResponseChars = 24_000
    private static let maxToolInputChars = 1_500
    private static let maxThinkingChars = 4_000
    private static let maxToolOutputChars = 3_000
    private static let maxDiffPatchChars = 12_000
    private static let maxToolsPerTurn = 48
    private static let maxDiffsPerTurn = 30
    private static let maxResponsesPerTurn = 16

    struct LookupContext: Sendable {
        let sessionID: String
        let terminalID: String?
        let source: String?
        let cwd: String?
        let hookSessionID: String?
        let liveSnapshot: SessionSnapshot?
        let remoteEndpoint: RemoteWorkspaceEndpoint?
        let maxTurns: Int
        let beforeTurnIndex: Int?
        let maxPayloadBytes: Int
        let snapshotRevision: Int
    }

    /// Captures live AdeckHUD hook metadata on the MainActor before loading
    /// the full transcript, tool steps, and diffs on a background task.
    @MainActor
    static func makeLookupContext(
        sessionID: String,
        terminalID: String?,
        source: String?,
        cwd: String?,
        maxTurns: Int,
        beforeTurnIndex: Int? = nil,
        maxTurnsCap: Int = 50,
        maxPayloadBytes: Int = defaultLegacyMaxPayloadBytes,
        snapshotRevision: Int = 0
    ) -> LookupContext {
        var hookSessionID: String?
        var snapshot: SessionSnapshot?

        if let terminalID, !terminalID.isEmpty,
           let match = AdeckHUDManager.shared.session(forSurfaceId: terminalID) {
            hookSessionID = match.sessionId
            snapshot = match.session
        } else if let direct = AdeckHUDManager.shared.session(forSessionId: sessionID) {
            hookSessionID = sessionID
            snapshot = direct
        }

        let effectiveCwd = cwd ?? snapshot?.cwd
        let effectiveSource = source ?? snapshot?.source

        var resolvedRemoteEndpoint: RemoteWorkspaceEndpoint?
        if snapshot?.isRemote == true,
           let terminalID, !terminalID.isEmpty,
           let surface = BaseTerminalController.allLive
            .flatMap(\.allManagedSurfaces)
            .first(where: { $0.id.uuidString == terminalID }) {
            var baseEndpoint = WorkspaceTargetResolver.resolve(for: surface)?.remoteEndpoint
            if let hookCwd = effectiveCwd?.trimmingCharacters(in: .whitespacesAndNewlines),
               !hookCwd.isEmpty, hookCwd != "~",
               let current = baseEndpoint {
                baseEndpoint = current.withPath(hookCwd)
            }
            resolvedRemoteEndpoint = baseEndpoint
        }

        let clampedBefore = beforeTurnIndex.map { max(0, $0) }
        return LookupContext(
            sessionID: sessionID,
            terminalID: terminalID,
            source: effectiveSource,
            cwd: effectiveCwd,
            hookSessionID: hookSessionID,
            liveSnapshot: snapshot,
            remoteEndpoint: resolvedRemoteEndpoint,
            maxTurns: max(1, min(maxTurns, max(1, maxTurnsCap))),
            beforeTurnIndex: clampedBefore,
            maxPayloadBytes: max(64_000, maxPayloadBytes),
            snapshotRevision: snapshotRevision
        )
    }

    static func loadDetailDictionary(context: LookupContext) -> [String: Any] {
        let record = resolveRecord(context: context)
        let rawDetail: AgentSessionDetail
        if let record {
            rawDetail = AgentSessionDetailLoader.load(
                record: record,
                liveSnapshot: context.liveSnapshot
            )
        } else {
            rawDetail = AgentSessionDetailLoader.fallbackDetail(from: context.liveSnapshot)
        }
        let detail = mergeLiveSnapshotTail(detail: rawDetail, liveSnapshot: context.liveSnapshot)

        let allTurns = AgentConversationTurnBuilder.build(detail: detail)
        let endIndex: Int = if let before = context.beforeTurnIndex {
            max(0, min(before, allTurns.count))
        } else {
            allTurns.count
        }
        let isTailWindow = (endIndex == allTurns.count)
        let selectedTurns = Array(allTurns[0..<endIndex].suffix(context.maxTurns))
        let isLiveRunning: Bool = {
            guard isTailWindow, let status = context.liveSnapshot?.status else { return false }
            return status != .idle
        }()

        var serializedTurns: [[String: Any]] = []
        serializedTurns.reserveCapacity(selectedTurns.count)
        var approxBytes = 256

        // Prioritize newest turns in the requested window if total payload approaches
        // the transport frame budget; always include at least one turn so pagination
        // makes strict forward progress even on oversized turns.
        for (revIndex, turn) in selectedTurns.reversed().enumerated() {
            let isLatest = revIndex == 0
            let encoded = serializeTurn(turn, isTurnRunning: isLatest && isLiveRunning)
            let size = (try? JSONSerialization.data(withJSONObject: encoded).count) ?? 4_096
            if !serializedTurns.isEmpty && approxBytes + size > context.maxPayloadBytes {
                break
            }
            approxBytes += size
            serializedTurns.append(encoded)
        }
        serializedTurns.reverse()

        let startTurnIndex = max(0, endIndex - serializedTurns.count)
        let hasMore = startTurnIndex > 0

        var payload: [String: Any] = [
            "session_id": context.sessionID,
            "total_turns": allTurns.count,
            "start_turn_index": startTurnIndex,
            "has_more": hasMore,
            "turns": serializedTurns,
            "snapshot_revision": context.snapshotRevision,
            "content_signature": AgentSessionContentSignature.value(for: detail),
        ]
        if let cwd = context.cwd, cwd.hasPrefix("/"), !cwd.contains("\0") {
            payload["working_directory"] = cwd
        }
        if let usage = detail.tokenUsage, usage.totalTokens > 0 {
            var usageDict: [String: Any] = [
                "input_tokens": usage.inputTokens,
                "output_tokens": usage.outputTokens,
                "total_tokens": usage.totalTokens,
            ]
            if let model = usage.model, !model.isEmpty {
                usageDict["model"] = model
            }
            payload["token_usage"] = usageDict
        }
        if let checklist = detail.checklist, !checklist.steps.isEmpty {
            payload["checklist"] = serializeChecklist(checklist)
        }
        return payload
    }

    private struct MessageTurnSegment {
        let prompt: String?
        var replies: [String]
    }

    private enum LiveTurnAlignment {
        case stale
        case aligned(matchedPrefixCount: Int)
    }

    /// Reconciles ordered live hook messages (`recentMessages`, falling back to
    /// `lastUserPrompt` / `lastAssistantMessage` when absent) onto disk-parsed
    /// transcript detail by turn-sequence alignment so un-flushed JSONL writes
    /// never regress or mis-pair replies across turn boundaries.
    static func mergeLiveSnapshotTail(
        detail: AgentSessionDetail,
        liveSnapshot: SessionSnapshot?
    ) -> AgentSessionDetail {
        guard let liveSnapshot else { return detail }
        var merged = detail

        let diskTurns = buildDiskTurnSegments(from: merged.messages)
        let liveTurns = buildLiveTurnSegments(from: liveSnapshot, diskTurns: diskTurns)
        guard !liveTurns.isEmpty else { return merged }

        let alignment = alignLiveTurns(liveTurns, against: diskTurns)
        switch alignment {
        case .stale:
            return merged

        case .aligned(let matchedCount):
            if matchedCount > 0, let lastDiskTurn = diskTurns.last {
                let alignedLive = liveTurns[matchedCount - 1]
                let lastDiskTurnID = merged.messages.last?.turnID
                let committedStart = diskTurns.count - matchedCount
                var existingReplies = lastDiskTurn.replies
                for reply in alignedLive.replies {
                    guard !matchesRecordedThinking(reply, in: merged.tools) else { continue }
                    if reply == "[回复完成]", !existingReplies.isEmpty { continue }
                    let alreadyPresent = existingReplies.contains { existing in
                        existing == reply || existing.hasSuffix(reply)
                    }
                    guard !alreadyPresent else { continue }
                    if isDriftedEarlierReply(
                        reply,
                        diskTurns: diskTurns,
                        liveTurns: liveTurns,
                        committedStart: committedStart,
                        matchedCount: matchedCount,
                        lastDiskReplies: existingReplies,
                        isAgentActive: liveSnapshot.status != .idle
                    ) {
                        continue
                    }
                    merged.messages.append(ConversationMessage(
                        isUser: false,
                        text: reply,
                        turnID: lastDiskTurnID,
                        timestamp: liveSnapshot.turnEndedAt ?? liveSnapshot.lastActivity
                    ))
                    existingReplies.append(reply)
                }
            }

            let trailingTurns = liveTurns.dropFirst(matchedCount)
            for liveTurn in trailingTurns {
                if let prompt = liveTurn.prompt {
                    merged.messages.append(ConversationMessage(
                        isUser: true,
                        text: prompt,
                        timestamp: liveSnapshot.turnStartedAt ?? liveSnapshot.lastActivity
                    ))
                }
                for reply in liveTurn.replies {
                    guard !matchesRecordedThinking(reply, in: merged.tools) else { continue }
                    merged.messages.append(ConversationMessage(
                        isUser: false,
                        text: reply,
                        timestamp: liveSnapshot.turnEndedAt ?? liveSnapshot.lastActivity
                    ))
                }
            }
            return merged
        }
    }

    private static func buildDiskTurnSegments(
        from messages: [ConversationMessage]
    ) -> [MessageTurnSegment] {
        var segments: [MessageTurnSegment] = []
        for message in messages {
            let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if message.isUser {
                guard !trimmed.isEmpty || !message.imageAttachments.isEmpty else { continue }
                segments.append(MessageTurnSegment(
                    prompt: trimmed.isEmpty ? nil : trimmed,
                    replies: []
                ))
            } else {
                guard !trimmed.isEmpty else { continue }
                if segments.isEmpty {
                    segments.append(MessageTurnSegment(prompt: nil, replies: [trimmed]))
                } else {
                    segments[segments.count - 1].replies.append(trimmed)
                }
            }
        }
        return segments
    }

    private static func buildLiveTurnSegments(
        from liveSnapshot: SessionSnapshot,
        diskTurns: [MessageTurnSegment]
    ) -> [MessageTurnSegment] {
        var ordered: [ChatMessage] = []
        if !liveSnapshot.recentMessages.isEmpty {
            for msg in liveSnapshot.recentMessages {
                if msg.isUser {
                    guard !JSONLTailer.isInternalUserText(msg.text) else { continue }
                    let cleaned = JSONLTailer.stripPromptWrappers(msg.text)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleaned.isEmpty, !JSONLTailer.isInternalUserText(cleaned) else { continue }
                    ordered.append(ChatMessage(isUser: true, text: cleaned))
                } else {
                    let trimmed = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    ordered.append(ChatMessage(isUser: false, text: trimmed))
                }
            }
        } else {
            let prompt: String? = liveSnapshot.lastUserPrompt.flatMap { raw in
                guard !JSONLTailer.isInternalUserText(raw) else { return nil }
                let cleaned = JSONLTailer.stripPromptWrappers(raw)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty, !JSONLTailer.isInternalUserText(cleaned) else { return nil }
                return cleaned
            }
            let reply: String? = {
                guard let trimmed = liveSnapshot.lastAssistantMessage?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                      !trimmed.isEmpty else {
                    return nil
                }
                return trimmed
            }()

            if let prompt {
                ordered.append(ChatMessage(isUser: true, text: prompt))
            }
            if let reply {
                let lastDiskPrompt = diskTurns.last?.prompt
                let isNewPrompt = (prompt != nil && prompt != lastDiskPrompt)
                let earlierTurns = isNewPrompt ? diskTurns[...] : diskTurns.dropLast()
                let replyAlreadyInEarlierTurn = earlierTurns.contains { turn in
                    turn.replies.contains { existing in
                        existing == reply || existing.hasSuffix(reply)
                    }
                }
                let isTurnStillActive = (liveSnapshot.status != .idle) || (liveSnapshot.turnEndedAt == nil)
                let shouldSkipStaleReply = replyAlreadyInEarlierTurn
                    && isTurnStillActive
                    && (isNewPrompt || (diskTurns.last?.replies.isEmpty ?? true))
                if !shouldSkipStaleReply {
                    ordered.append(ChatMessage(isUser: false, text: reply))
                }
            }
        }

        var segments: [MessageTurnSegment] = []
        for msg in ordered {
            if msg.isUser {
                segments.append(MessageTurnSegment(prompt: msg.text, replies: []))
            } else if segments.isEmpty {
                segments.append(MessageTurnSegment(prompt: nil, replies: [msg.text]))
            } else if segments[segments.count - 1].replies.last != msg.text {
                segments[segments.count - 1].replies.append(msg.text)
            }
        }
        return segments
    }

    private static func alignLiveTurns(
        _ liveTurns: [MessageTurnSegment],
        against diskTurns: [MessageTurnSegment]
    ) -> LiveTurnAlignment {
        let diskCount = diskTurns.count
        let liveCount = liveTurns.count
        guard diskCount > 0 else { return .aligned(matchedPrefixCount: 0) }

        let maxOverlap = min(diskCount, liveCount)
        if maxOverlap > 0 {
            for overlap in stride(from: maxOverlap, through: 1, by: -1) {
                let diskStart = diskCount - overlap
                var promptsCompatible = true
                var repliesCompatible = true
                var hasExplicitPromptMatch = false

                for k in 0..<overlap {
                    let dPrompt = diskTurns[diskStart + k].prompt
                    let lPrompt = liveTurns[k].prompt
                    if let lPrompt {
                        if dPrompt != lPrompt {
                            promptsCompatible = false
                            break
                        }
                        hasExplicitPromptMatch = true
                    } else if overlap > 1 && k != 0 {
                        promptsCompatible = false
                        break
                    }

                    let dReplies = diskTurns[diskStart + k].replies
                    let lReplies = liveTurns[k].replies
                    if !dReplies.isEmpty && !lReplies.isEmpty {
                        let hasAnyOverlap = lReplies.contains { liveReply in
                            dReplies.contains { dReply in
                                dReply == liveReply
                                    || dReply.hasSuffix(liveReply)
                                    || liveReply.hasSuffix(dReply)
                            }
                        }
                        let isTailOverlap = (k == overlap - 1)
                        if !hasAnyOverlap && (!isTailOverlap || overlap > 1) {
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

        if liveCount <= diskCount, liveTurns.allSatisfy({ $0.prompt != nil }) {
            let maxStart = diskCount - liveCount
            for start in 0..<maxStart {
                var sliceMatches = true
                for k in 0..<liveCount {
                    if diskTurns[start + k].prompt != liveTurns[k].prompt {
                        sliceMatches = false
                        break
                    }
                }
                if sliceMatches {
                    return .stale
                }
            }
        }

        return .aligned(matchedPrefixCount: 0)
    }

    private static func isDriftedEarlierReply(
        _ reply: String,
        diskTurns: [MessageTurnSegment],
        liveTurns: [MessageTurnSegment],
        committedStart: Int,
        matchedCount: Int,
        lastDiskReplies: [String],
        isAgentActive: Bool
    ) -> Bool {
        guard lastDiskReplies.isEmpty, diskTurns.count > 1 else { return false }
        for idx in 0..<(diskTurns.count - 1) {
            let matchesEarlier = diskTurns[idx].replies.contains { existing in
                existing == reply || existing.hasSuffix(reply)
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

    /// Returns `true` when `liveReply` is already recorded as an internal thinking
    /// step on disk (for instance when Cursor's JSONL flattens reasoning into text
    /// while `store.db` separates it into `__thinking__` steps).
    private static func matchesRecordedThinking(
        _ liveReply: String,
        in tools: [AgentToolUse]
    ) -> Bool {
        let candidate = normalizedThinkingSample(liveReply)
        guard !candidate.isEmpty else { return false }
        for tool in tools.reversed() where tool.isThinking {
            let thought = normalizedThinkingSample(tool.input)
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

    private static func resolveRecord(context: LookupContext) -> AgentSessionRecord? {
        if let snapshot = context.liveSnapshot, let hookID = context.hookSessionID {
            let live = AgentSessionRecord(
                hookSession: snapshot,
                sessionId: hookID,
                remoteEndpoint: context.remoteEndpoint
            )
            if !live.transcriptPath.isEmpty {
                return live
            }
            if let cwd = context.cwd, !cwd.isEmpty {
                let candidates = AgentSessionScanner.sessions(
                    source: live.source,
                    cwd: cwd,
                    limit: 100
                )
                if let match = candidates.first(where: {
                    $0.id == live.id || $0.id == snapshot.providerSessionId
                }) {
                    return CurrentAgentResolver.displayRecord(live: live, recorded: match) ?? match
                }
            }
            return live
        }

        if let rawSource = context.source, let cwd = context.cwd, !cwd.isEmpty {
            let agentSource = AgentSessionRecord.source(forSessionSource: rawSource)
            let candidates = AgentSessionScanner.sessions(
                source: agentSource,
                cwd: cwd,
                limit: 100
            )
            if let match = candidates.first(where: { $0.id == context.sessionID }) {
                return match
            }
        }
        return nil
    }

    private static func serializeTurn(
        _ turn: AgentConversationTurn,
        isTurnRunning: Bool = false
    ) -> [String: Any] {
        let mergedDiffs = Array(turn.mergedDiffs.prefix(maxDiffsPerTurn))
        let tools = Array(turn.tools.suffix(maxToolsPerTurn))
        let responses = Array(turn.responses.suffix(maxResponsesPerTurn))
        let timelineBlocks = CodexTurnTimelineBuilder.build(
            turn: turn,
            isTurnRunning: isTurnRunning
        )
        let serializedTimeline: [[String: Any]] = timelineBlocks.map { block in
            switch block {
            case .assistantMessage(let id, let message, _, _):
                return [
                    "id": id,
                    "kind": "assistant_message",
                    "text": truncate(message.text, maxChars: maxResponseChars),
                ]
            case .toolGroup(let id, _, let groupTools, let duration, let isRunning):
                var entry: [String: Any] = [
                    "id": id,
                    "kind": "tool_group",
                    "tools": Array(groupTools.suffix(maxToolsPerTurn)).map(serializeTool),
                    "is_running": isRunning,
                ]
                if let duration, duration.isFinite, duration >= 0 {
                    entry["duration"] = duration
                }
                return entry
            }
        }

        var dict: [String: Any] = [
            "id": turn.id,
            "responses": responses.map { truncate($0.text, maxChars: maxResponseChars) },
            "tools": tools.map(serializeTool),
            "diffs": mergedDiffs.map(serializeDiff),
            "timeline": serializedTimeline,
        ]
        if let prompt = turn.prompt?.text, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            dict["prompt"] = truncate(prompt, maxChars: maxPromptChars)
        }
        if let duration = turn.duration, duration.isFinite, duration >= 0 {
            dict["duration"] = duration
        }
        return dict
    }

    private static func serializeChecklist(_ checklist: AgentSessionChecklist) -> [String: Any] {
        let serializedSteps: [[String: Any]] = checklist.steps.map { step in
            var entry: [String: Any] = [
                "title": step.title,
                "status": step.status.rawValue,
            ]
            if let rawID = step.rawID, !rawID.isEmpty {
                entry["id"] = rawID
            }
            if let activeForm = step.activeForm, !activeForm.isEmpty {
                entry["active_form"] = activeForm
            }
            if let priority = step.priority, !priority.isEmpty {
                entry["priority"] = priority
            }
            return entry
        }
        var dict: [String: Any] = ["steps": serializedSteps]
        if let explanation = checklist.explanation, !explanation.isEmpty {
            dict["explanation"] = explanation
        }
        if let sourceTool = checklist.sourceTool, !sourceTool.isEmpty {
            dict["source_tool"] = sourceTool
        }
        if let turnID = checklist.turnID, !turnID.isEmpty {
            dict["turn_id"] = turnID
        }
        if let updatedAt = checklist.updatedAt {
            dict["updated_at_secs"] = updatedAt.timeIntervalSince1970
        }
        return dict
    }

    private static func serializeTool(_ tool: AgentToolUse) -> [String: Any] {
        let category = tool.checklistMeta != nil ? "plan" : classifyToolCategory(tool.name)
        let summary = tool.checklistMeta?.localizedSummary() ?? summarizeTool(tool, category: category)
        let status: String
        switch tool.status {
        case .completed: status = "completed"
        case .failed: status = "failed"
        case .running: status = "running"
        }
        let maxInput = tool.isThinking ? maxThinkingChars : maxToolInputChars
        var dict: [String: Any] = [
            "id": tool.id,
            "name": tool.name,
            "category": category,
            "title": summary.title,
            "input": truncate(tool.input, maxChars: maxInput),
            "status": status,
        ]
        if let subtitle = summary.subtitle, !subtitle.isEmpty {
            dict["subtitle"] = truncate(subtitle, maxChars: 240)
        }
        if let output = tool.output, !output.isEmpty {
            dict["output"] = truncate(output, maxChars: maxToolOutputChars)
        }
        return dict
    }

    private static func serializeDiff(_ diff: AgentCodeDiff) -> [String: Any] {
        [
            "id": diff.id,
            "file_path": diff.filePath,
            "patch": truncate(diff.patch, maxChars: maxDiffPatchChars),
            "additions": max(0, diff.additions),
            "deletions": max(0, diff.deletions),
        ]
    }

    private static func classifyToolCategory(_ toolName: String) -> String {
        if toolName == AgentToolUse.thinkingToolName {
            return "thinking"
        }
        let lower = toolName.lowercased()
        if lower == "shell" || lower == "bash" || lower.contains("exec")
            || lower.contains("terminal") || lower.contains("command") || lower == "run" {
            return "command"
        }
        if lower == "read" || lower.contains("read_file") || lower.contains("view_file")
            || lower == "cat" || lower == "open_file" {
            return "read"
        }
        if lower == "grep" || lower == "glob" || lower.contains("search")
            || lower.contains("find") || lower == "ripgrep" || lower == "rg"
            || lower.contains("list_dir") || lower == "ls" {
            return "search"
        }
        if lower == "strreplace" || lower == "write" || lower == "edit"
            || lower == "delete" || lower == "delete_file" || lower == "remove_file"
            || lower.contains("patch") || lower.contains("write_file")
            || lower.contains("edit_file") || lower.contains("replace")
            || lower.contains("notebook") {
            return "edit"
        }
        return "other"
    }

    private static func summarizeTool(
        _ tool: AgentToolUse,
        category: String
    ) -> (title: String, subtitle: String?) {
        let trimmedInput = tool.input.trimmingCharacters(in: .whitespacesAndNewlines)
        if category == "thinking" {
            let preview = trimmedInput.isEmpty
                ? nil
                : firstLine(trimmedInput)
                    .replacingOccurrences(of: "**", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            return (
                String(localized: "Thought"),
                (preview?.isEmpty == false) ? preview : nil
            )
        }
        var parsedDict: [String: Any]?
        if trimmedInput.hasPrefix("{"),
           let data = trimmedInput.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            parsedDict = obj
        }

        if let obj = parsedDict {
            if let desc = obj["description"] as? String, !desc.isEmpty {
                let sub = (obj["command"] as? String)
                    ?? (obj["file_path"] as? String)
                    ?? (obj["path"] as? String)
                    ?? (obj["pattern"] as? String)
                return (desc, sub)
            }
            if let cmd = obj["command"] as? String, !cmd.isEmpty {
                return (tool.name, firstLine(cmd))
            }
            if let path = (obj["file_path"] as? String) ?? (obj["path"] as? String), !path.isEmpty {
                return (tool.name, path)
            }
            if let pattern = (obj["pattern"] as? String) ?? (obj["query"] as? String), !pattern.isEmpty {
                return (tool.name, pattern)
            }
        }

        if !trimmedInput.isEmpty {
            return (tool.name, firstLine(trimmedInput))
        }
        return (tool.name, nil)
    }

    private static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return String(line.prefix(200))
    }

    private static func truncate(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        return String(text.prefix(maxChars)) + "\n…"
    }
}
#endif
