import Foundation

/// Routes TraeCli's background threads into the top-level session owned by the
/// same CLI process and Adeck surface. TraeCli can spawn internal work such as
/// memory consolidation with a distinct session ID while keeping one CLI
/// process alive; those threads are subagents, not additional terminal agents.
public enum InternalSessionRouting {
    public static func traeCliCanonicalSessionId(
        source: String?,
        incomingSessionId: String?,
        cliPid: pid_t?,
        surfaceId: String?,
        sessions: [String: SessionSnapshot]
    ) -> String? {
        guard SessionSnapshot.normalizedSupportedSource(source) == "traecli",
              let incomingSessionId,
              !incomingSessionId.isEmpty,
              let cliPid,
              cliPid > 0,
              let surfaceId,
              !surfaceId.isEmpty else {
            return nil
        }

        let candidates = sessions.filter { _, session in
            SessionSnapshot.normalizedSupportedSource(session.source) == "traecli"
                && session.cliPid == cliPid
                && session.adeckSurfaceId == surfaceId
        }

        return candidates.min { lhs, rhs in
            if lhs.value.startTime != rhs.value.startTime {
                return lhs.value.startTime < rhs.value.startTime
            }
            return lhs.key < rhs.key
        }?.key
    }

    public static func traeCliDuplicateSessionIds(
        source: String?,
        incomingSessionId: String?,
        cliPid: pid_t?,
        surfaceId: String?,
        sessions: [String: SessionSnapshot]
    ) -> [String] {
        guard let canonicalId = traeCliCanonicalSessionId(
            source: source,
            incomingSessionId: incomingSessionId,
            cliPid: cliPid,
            surfaceId: surfaceId,
            sessions: sessions
        ) else {
            return []
        }

        return sessions.compactMap { sessionId, session in
            guard SessionSnapshot.normalizedSupportedSource(session.source) == "traecli",
                  session.cliPid == cliPid,
                  session.adeckSurfaceId == surfaceId,
                  sessionId != canonicalId else {
                return nil
            }
            return sessionId
        }.sorted()
    }

    /// Extract the parent conversation ID when Cursor stores a subagent
    /// transcript under `.../agent-transcripts/<parentId>/subagents/<childId>.jsonl`.
    public static func cursorSubagentParentId(fromTranscriptPath transcriptPath: String?) -> String? {
        guard let transcriptPath, !transcriptPath.isEmpty else { return nil }
        let components = URL(fileURLWithPath: transcriptPath).pathComponents
        guard let subagentsIndex = components.lastIndex(of: "subagents"),
              subagentsIndex >= 1,
              subagentsIndex + 1 < components.count else {
            return nil
        }
        let parentId = components[subagentsIndex - 1]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return parentId.isEmpty ? nil : parentId
    }

    /// Resolve a sibling top-level Cursor transcript path for `conversationId`
    /// inside the same `.../agent-transcripts/` directory as `referenceTranscriptPath`.
    public static func cursorSiblingTranscriptPath(
        forConversationId conversationId: String,
        referenceTranscriptPath: String?
    ) -> String? {
        guard !conversationId.isEmpty,
              let referenceTranscriptPath,
              !referenceTranscriptPath.isEmpty else {
            return nil
        }
        let refURL = URL(fileURLWithPath: referenceTranscriptPath)
        let components = refURL.pathComponents
        guard let transcriptsIndex = components.lastIndex(of: "agent-transcripts") else {
            return nil
        }
        let baseComponents = Array(components[...transcriptsIndex])
        let basePath = NSString.path(withComponents: baseComponents)
        let candidates = [
            "\(basePath)/\(conversationId)/\(conversationId).jsonl",
            "\(basePath)/\(conversationId).jsonl",
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    /// Work around Cursor CLI keeping its local tool executor bound to the
    /// process-startup `conversationId` (e.g. a restored `--resume=<oldId>`
    /// session) after the user switches chats via `/new` or `/resume`.
    ///
    /// In Cursor CLI, local tool hooks (`preToolUse`, `postToolUse`,
    /// `postToolUseFailure`, `beforeShellExecution`, `afterShellExecution`,
    /// `beforeReadFile`, `afterFileEdit`, `beforeMCPExecution`,
    /// `afterMCPExecution`) read `generation_id` dynamically from the active
    /// conversation ref (`j.current = newChatId`), while `conversation_id` and
    /// `transcript_path` remain frozen at the startup chat ID. Real subagents
    /// pass `conversation_id == generation_id` and a `/subagents/` transcript
    /// path, whereas random per-turn `generation_id`s from server hooks neither
    /// match an active session nor have an on-disk transcript.
    public static func cursorSwitchedToolConversation(
        source: String?,
        eventName: String?,
        rawSessionId: String?,
        generationId: String?,
        transcriptPath: String?,
        hasExplicitSubagentMarker: Bool,
        sessions: [String: SessionSnapshot],
        resolveTranscriptPath: (String) -> String?
    ) -> (sessionId: String, transcriptPath: String?)? {
        guard isCursorFamily(source),
              !hasExplicitSubagentMarker,
              let normalizedEvent = eventName.map(EventNormalizer.normalize),
              normalizedEvent == "PreToolUse"
                  || normalizedEvent == "PostToolUse"
                  || normalizedEvent == "PostToolUseFailure",
              let rawSessionId, !rawSessionId.isEmpty,
              let generationId, !generationId.isEmpty,
              generationId != rawSessionId else {
            return nil
        }

        let resolvedTranscript = cursorSiblingTranscriptPath(
            forConversationId: generationId,
            referenceTranscriptPath: transcriptPath
        ) ?? resolveTranscriptPath(generationId)

        let matchesTrackedSession: Bool = {
            guard let existing = sessions[generationId] else { return false }
            return isCursorFamily(existing.source)
        }()

        guard matchesTrackedSession || resolvedTranscript != nil else {
            return nil
        }

        return (sessionId: generationId, transcriptPath: resolvedTranscript)
    }

    /// Cursor's Task / explore / best-of-n children get their own conversation
    /// UUID and fire the same hooks as a top-level chat. They inherit
    /// `ADECK_SURFACE_ID` from the Adeck pane that launched Cursor, so
    /// they would otherwise appear as extra Agent Status cards.
    ///
    /// For live hooks (`isLiveHook == true`), only fold when:
    /// 1. The payload carries explicit subagent linkage (`parent_conversation_id`,
    ///    `parent_tool_call_id`, `subagent_id`, `/subagents/` transcript path, or
    ///    `SubagentStart`/`SubagentStop`), OR
    /// 2. The incoming ID is already tracked as a subagent of an existing Cursor
    ///    session on this surface (so trailing `Stop`/`PostToolUse` hooks settle), OR
    /// 3. A non-top-level hook arrives while another Cursor session on the same
    ///    surface is actively working (`status != .idle`).
    ///
    /// Never fold top-level `SessionStart` or `UserPromptSubmit` (`beforeSubmitPrompt`)
    /// hooks without explicit subagent markers, and never heuristically fold a live
    /// conversation into an idle session — otherwise `/resume` and `/new` in Cursor
    /// CLI get misrouted as fake Task children of an idle/empty `sessionStart` stub.
    public static func cursorChildParentSessionId(
        source: String?,
        incomingSessionId: String?,
        surfaceId: String?,
        incomingStartTime: Date? = nil,
        eventName: String? = nil,
        explicitParentConversationId: String? = nil,
        hasExplicitSubagentMarker: Bool = false,
        isLiveHook: Bool = false,
        sessions: [String: SessionSnapshot],
        now: Date = Date()
    ) -> String? {
        guard isCursorFamily(source),
              let incomingSessionId,
              !incomingSessionId.isEmpty else {
            return nil
        }

        if let explicitParent = explicitParentConversationId?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitParent.isEmpty,
           explicitParent != incomingSessionId,
           let parentSession = sessions[explicitParent],
           isCursorFamily(parentSession.source) {
            return explicitParent
        }

        guard let surfaceId, !surfaceId.isEmpty else {
            return nil
        }

        let normalizedEvent = eventName.map(EventNormalizer.normalize)
        let isTopLevelTurnBoundary = normalizedEvent == "SessionStart"
            || normalizedEvent == "UserPromptSubmit"

        if isLiveHook {
            if !hasExplicitSubagentMarker, sessions[incomingSessionId] != nil {
                // Already tracked as its own top-level session (e.g. created by
                // `beforeSubmitPrompt` or `sessionStart`); never delete or
                // re-parent it under an older Cursor session on the same surface.
                return nil
            }

            if !hasExplicitSubagentMarker, !isTopLevelTurnBoundary {
                let trackedParent = sessions
                    .filter { sessionId, session in
                        sessionId != incomingSessionId
                            && isCursorFamily(session.source)
                            && session.adeckSurfaceId == surfaceId
                            && (session.subagents[incomingSessionId] != nil
                                || session.stoppedSubagentIds[incomingSessionId] != nil)
                    }
                    .min { lhs, rhs in
                        if lhs.value.startTime != rhs.value.startTime {
                            return lhs.value.startTime < rhs.value.startTime
                        }
                        return lhs.key < rhs.key
                    }?
                    .key
                if let trackedParent {
                    return trackedParent
                }
            }

            if !hasExplicitSubagentMarker, isTopLevelTurnBoundary {
                return nil
            }
        }

        let parents = sessions.filter { sessionId, session in
            guard sessionId != incomingSessionId,
                  isCursorFamily(session.source),
                  session.adeckSurfaceId == surfaceId else {
                return false
            }
            if isLiveHook && !hasExplicitSubagentMarker {
                // An idle Cursor session sitting at the prompt cannot spawn a
                // brand-new heuristic Task child.
                guard session.status != .idle else { return false }
            }
            return isLikelyCursorTaskParent(
                parent: session,
                incomingStartTime: incomingStartTime,
                now: now
            )
        }

        return parents.min { lhs, rhs in
            if lhs.value.startTime != rhs.value.startTime {
                return lhs.value.startTime < rhs.value.startTime
            }
            return lhs.key < rhs.key
        }?.key
    }

    public static func isCursorFamily(_ source: String?) -> Bool {
        switch SessionSnapshot.normalizedSupportedSource(source) {
        case "cursor", "cursor-cli":
            return true
        default:
            return false
        }
    }

    /// A parent that is currently working, just went idle, or started the
    /// incoming session in the same 15-minute burst. A later independent
    /// Cursor chat on the same inherited surface stays its own card.
    public static func isLikelyCursorTaskParent(
        parent: SessionSnapshot,
        incomingStartTime: Date?,
        now: Date = Date()
    ) -> Bool {
        if let start = incomingStartTime, start < parent.startTime {
            return false
        }
        if parent.status != .idle {
            return true
        }
        if now.timeIntervalSince(parent.lastActivity) < 300 {
            return true
        }
        guard let start = incomingStartTime else { return false }
        let delta = start.timeIntervalSince(parent.startTime)
        return delta <= 15 * 60
    }

    /// Identifies idle top-level hook sessions owned by the exact same local CLI
    /// process and Adeck terminal surface when that process switches to a new
    /// conversation in place (for example `/new`, `/resume`, or `/clear` in
    /// `agy`, Claude Code, or Codex).
    ///
    /// Safety guards:
    /// - Only matches non-remote, non-native-app hook sessions with identical
    ///   normalized source, positive `cliPid` (plus matching `cliStartTime` when
    ///   both are known), and identical `adeckSurfaceId`.
    /// - Never supersedes an active (`status != .idle`) session or a session
    ///   with live subagents, so a child conversation arriving before its
    ///   lineage row flushes can never evict its running parent.
    public static func supersededSameProcessSessionIds(
        incomingSessionId: String,
        source: String?,
        cliPid: pid_t?,
        cliStartTime: Date?,
        surfaceId: String?,
        isRemote: Bool,
        isNativeAppMode: Bool,
        allowSupersedingActiveSameProcessCursor: Bool = false,
        sessions: [String: SessionSnapshot]
    ) -> [String] {
        guard !isRemote,
              !isNativeAppMode,
              !incomingSessionId.isEmpty,
              let normalizedSource = SessionSnapshot.normalizedSupportedSource(source),
              let cliPid,
              cliPid > 0,
              let surfaceId,
              !surfaceId.isEmpty else {
            return []
        }

        let isCursor = isCursorFamily(normalizedSource)
        return sessions.compactMap { existingId, existing in
            let existingSource = SessionSnapshot.normalizedSupportedSource(existing.source)
            let sameSource = existingSource == normalizedSource
                || (isCursorFamily(existingSource) && isCursor)
            let statusAllowsSupersede = existing.status == .idle
                || (allowSupersedingActiveSameProcessCursor && isCursor)
            guard existingId != incomingSessionId,
                  existing.telemetryOrigin == .hook,
                  !existing.isRemote,
                  !existing.isNativeAppMode,
                  statusAllowsSupersede,
                  existing.subagents.isEmpty,
                  sameSource,
                  existing.cliPid == cliPid,
                  existing.adeckSurfaceId == surfaceId else {
                return nil
            }
            if let incomingStart = cliStartTime, let existingStart = existing.cliStartTime,
               incomingStart != existingStart {
                return nil
            }
            return existingId
        }.sorted()
    }

    /// Deduplicates persisted/restored sessions that share the exact same local
    /// CLI process and Adeck surface, returning the older idle session IDs to
    /// drop while keeping the most recently active conversation.
    public static func duplicateRestoredSameProcessSessionIds(
        sessions: [String: SessionSnapshot]
    ) -> [String] {
        struct ProcessSurfaceKey: Hashable {
            let source: String
            let cliPid: pid_t
            let surfaceId: String
        }

        var grouped: [ProcessSurfaceKey: [(id: String, session: SessionSnapshot)]] = [:]
        for (id, session) in sessions {
            guard session.telemetryOrigin == .hook,
                  !session.isRemote,
                  !session.isNativeAppMode,
                  let source = SessionSnapshot.normalizedSupportedSource(session.source),
                  let cliPid = session.cliPid, cliPid > 0,
                  let surfaceId = session.adeckSurfaceId, !surfaceId.isEmpty else {
                continue
            }
            let key = ProcessSurfaceKey(source: source, cliPid: cliPid, surfaceId: surfaceId)
            grouped[key, default: []].append((id: id, session: session))
        }

        var toRemove: [String] = []
        for entries in grouped.values where entries.count > 1 {
            guard let keeper = entries.max(by: { lhs, rhs in
                let lhsActive = lhs.session.status != .idle
                let rhsActive = rhs.session.status != .idle
                if lhsActive != rhsActive { return !lhsActive && rhsActive }
                if lhs.session.lastActivity != rhs.session.lastActivity {
                    return lhs.session.lastActivity < rhs.session.lastActivity
                }
                if lhs.session.startTime != rhs.session.startTime {
                    return lhs.session.startTime < rhs.session.startTime
                }
                return lhs.id < rhs.id
            }) else { continue }

            for entry in entries where entry.id != keeper.id {
                guard entry.session.status == .idle,
                      entry.session.subagents.isEmpty else { continue }
                if let keeperStart = keeper.session.cliStartTime,
                   let entryStart = entry.session.cliStartTime,
                   keeperStart != entryStart {
                    continue
                }
                toRemove.append(entry.id)
            }
        }
        return toRemove.sorted()
    }
}

/// Canonical recognition of bare interactive CLI slash commands that clear or
/// reset the active conversation in place (e.g. `/clear`, `/new`, `/reset`).
public enum AgentConversationResetCommand {
    private static let commands: Set<String> = [
        "/clear", "/new", "/reset",
    ]

    /// Returns `true` when `rawText` is a bare single-token conversation reset
    /// slash command with no extra arguments.
    public static func isConversationResetCommand(_ rawText: String) -> Bool {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"),
              !trimmed.contains(where: \.isWhitespace) else {
            return false
        }
        return commands.contains(trimmed.lowercased())
    }
}
