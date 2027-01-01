import Foundation
import AdeckCore

private struct TranscriptActivityRequest: Sendable {
    let sessionId: String
    let session: SessionSnapshot
}

private struct TranscriptActivityResult: Sendable {
    let sessionId: String
    let source: String
    let path: String?
    let activity: Date?
    let transcriptCompletion: TranscriptTurnEvent?
}

extension AppState {
    /// Start watching a session's transcript file for appended lines. Safe to call
    /// repeatedly with the same (session, path) pair — the tailer reattaches only
    /// when the path actually changed.
    func attachTranscriptTailerIfNeeded(sessionId: String) {
        guard let session = sessions[sessionId] else { return }
        let source = session.source
        let normalizedSource = SessionSnapshot.normalizedSupportedSource(source) ?? source

        let path: String
        if let existing = session.transcriptPath, !existing.isEmpty,
           FileManager.default.fileExists(atPath: existing) {
            path = existing
        } else if (normalizedSource == "cursor" || normalizedSource == "cursor-cli"),
                  let resolved = Self.cursorTranscriptPath(sessionId: sessionId, cwd: session.cwd) {
            sessions[sessionId]?.transcriptPath = resolved
            path = resolved
        } else if normalizedSource == "google-antigravity",
                  let resolved = Self.antigravityTranscriptPath(sessionId: session.providerSessionId ?? sessionId) {
            sessions[sessionId]?.transcriptPath = resolved
            path = resolved
        } else {
            return
        }
        if attachedTranscriptPaths[sessionId] == path { return }
        attachedTranscriptPaths[sessionId] = path

        // Backfill messages and any recent `/rename` custom title from the transcript file
        let (backfilledModel, messages) = normalizedSource == "codex"
            ? Self.readRecentFromCodexTranscript(path: path)
            : Self.readRecentFromTranscript(path: path)
        let tailDelta = Self.readTailTitleDelta(path: path)
        if (!messages.isEmpty || tailDelta.sessionTitle != nil || backfilledModel != nil),
           var session = sessions[sessionId] {
            if let backfilledModel, !backfilledModel.isEmpty,
               (session.model == nil || session.model?.isEmpty == true) {
                session.model = backfilledModel
            }
            if !messages.isEmpty {
                session.recentMessages = messages
                if let lastUser = messages.last(where: { $0.isUser }) {
                    session.lastUserPrompt = lastUser.text
                    if session.lastUserPromptAt == nil,
                       let lastUserTs = tailDelta.messages.last(where: { $0.isUser && $0.timestamp != nil })?.timestamp {
                        session.lastUserPromptAt = lastUserTs
                    }
                }
                if let lastAssistant = messages.last(where: { !$0.isUser }) {
                    session.lastAssistantMessage = lastAssistant.text
                }
            }
            if let title = tailDelta.sessionTitle, let source = tailDelta.sessionTitleSource {
                if source == .claudeCustomTitle || session.sessionTitleSource != .claudeCustomTitle {
                    session.sessionTitle = title
                    session.sessionTitleSource = source
                }
                if source == .claudeCustomTitle {
                    session.customTitleSupersedesPrompt = tailDelta.titleUpdatedAfterLastPrompt
                }
            }
            sessions[sessionId] = session
        }

        transcriptTailer.attach(
            sessionId: sessionId,
            filePath: path,
            detectsExistingTurnEvent: normalizedSource == "traecli" || normalizedSource == "codex",
            existingTurnEventSource: normalizedSource
        )
    }

    /// Stop watching a session's transcript. Called when the session is removed or
    /// when a new transcript path supersedes an older one.
    func detachTranscriptTailer(sessionId: String) {
        attachedTranscriptPaths.removeValue(forKey: sessionId)
        transcriptTailer.detach(sessionId: sessionId)
    }

    /// Apply an incremental update produced by the tailer. Runs on the main actor.
    func applyTranscriptDelta(_ delta: ConversationTailDelta) {
        guard var session = sessions[delta.sessionId] else { return }
        var mutated = false
        var statusChanged = false

        if !delta.messages.isEmpty {
            // Reconcile the hook-vs-tailer race: when `UserPromptSubmit(U2)` fired
            // before disk flushed `[A1, U2]`, `recentMessages` ends with `User(U2)`.
            // Pop that trailing prompt before replaying the ordered disk delta so
            // `A1` lands before `U2` instead of producing `[U1, U2, A1]`.
            let poppedTrailingUserPromptText: String?
            if let trailing = session.recentMessages.last, trailing.isUser,
               let matchIdx = delta.messages.firstIndex(where: { $0.isUser && $0.text == trailing.text }),
               matchIdx > 0,
               delta.messages[..<matchIdx].contains(where: { !$0.isUser }) {
                poppedTrailingUserPromptText = trailing.text
                session.recentMessages.removeLast()
            } else {
                poppedTrailingUserPromptText = nil
            }

            for msg in delta.messages {
                if msg.isUser {
                    let isSameReconciledPrompt = (poppedTrailingUserPromptText == msg.text)
                    let isNewUserTurnMessage = session.lastUserPrompt != msg.text
                        || (!isSameReconciledPrompt
                            && session.recentMessages.last?.matches(isUser: true, text: msg.text) != true)
                    if session.lastUserPrompt != msg.text {
                        session.lastUserPrompt = msg.text
                        session.customTitleSupersedesPrompt = false
                        mutated = true
                    }
                    if isNewUserTurnMessage {
                        session.lastUserPromptAt = msg.timestamp ?? Date()
                        mutated = true
                    } else if session.lastUserPromptAt == nil, let ts = msg.timestamp {
                        session.lastUserPromptAt = ts
                        mutated = true
                    }
                    if session.recentMessages.last?.matches(isUser: true, text: msg.text) != true {
                        session.addRecentMessage(ChatMessage(isUser: true, text: msg.text))
                        mutated = true
                    }
                } else {
                    let chatMsg = ChatMessage(isUser: false, text: msg.text)
                    // If a late Turn-1 reply arrives on its own after a Turn-2
                    // UserPromptSubmit hook already appended `U2` directly after `U1`,
                    // and its JSONL timestamp predates Turn 2's start, slot it
                    // between `U1` and `U2`.
                    let count = session.recentMessages.count
                    if count >= 2,
                       session.recentMessages[count - 1].isUser,
                       session.recentMessages[count - 2].isUser,
                       let msgTimestamp = msg.timestamp,
                       let turnStartedAt = session.turnStartedAt,
                       msgTimestamp.timeIntervalSince(turnStartedAt) < -0.1 {
                        session.insertRecentMessage(chatMsg, at: count - 1)
                        if session.lastAssistantMessage != msg.text {
                            session.lastAssistantMessage = msg.text
                        }
                        mutated = true
                    } else {
                        if session.lastAssistantMessage != msg.text {
                            session.lastAssistantMessage = msg.text
                            mutated = true
                        }
                        if session.recentMessages.last?.isUser == false {
                            if session.recentMessages.last?.text != msg.text {
                                session.recentMessages[session.recentMessages.count - 1] = chatMsg
                                mutated = true
                            }
                        } else {
                            session.addRecentMessage(chatMsg)
                            mutated = true
                        }
                    }
                }
            }
        } else {
            if let prompt = delta.lastUserPrompt, session.lastUserPrompt != prompt {
                session.lastUserPrompt = prompt
                session.lastUserPromptAt = Date()
                session.customTitleSupersedesPrompt = false
                if session.recentMessages.last?.matches(isUser: true, text: prompt) != true {
                    session.addRecentMessage(ChatMessage(isUser: true, text: prompt))
                }
                mutated = true
            }
            if let reply = delta.lastAssistantMessage, session.lastAssistantMessage != reply {
                session.lastAssistantMessage = reply
                if session.recentMessages.last?.isUser == false {
                    session.recentMessages[session.recentMessages.count - 1] = ChatMessage(
                        isUser: false,
                        text: reply
                    )
                } else {
                    session.addRecentMessage(ChatMessage(isUser: false, text: reply))
                }
                mutated = true
            }
        }

        let observedUserPrompt = delta.lastUserPrompt != nil || delta.messages.contains(where: \.isUser)
        if observedUserPrompt,
           delta.latestTurnEvent == nil,
           session.status == .idle,
           hasProcessMonitor(for: delta.sessionId),
           InternalSessionRouting.isCursorFamily(session.source) {
            // Cursor appended a new user prompt without a subsequent `turn_ended`
            // marker. Reopen the turn immediately so live progress and tool hooks
            // are tracked even when `beforeSubmitPrompt` was not delivered.
            session.status = .processing
            session.interrupted = false
            session.turnStartedAt = Date()
            session.turnEndedAt = nil
            session.currentTool = nil
            session.toolDescription = nil
            activeSessionId = delta.sessionId
            statusChanged = true
            mutated = true
        }
        if let title = delta.sessionTitle, let source = delta.sessionTitleSource {
            let allowUpdate = source == .claudeCustomTitle || session.sessionTitleSource != .claudeCustomTitle
            if allowUpdate {
                if session.sessionTitle != title || session.sessionTitleSource != source {
                    session.sessionTitle = title
                    session.sessionTitleSource = source
                    mutated = true
                }
                if source == .claudeCustomTitle {
                    if session.customTitleSupersedesPrompt != delta.titleUpdatedAfterLastPrompt {
                        session.customTitleSupersedesPrompt = delta.titleUpdatedAfterLastPrompt
                        mutated = true
                    }
                }
            }
        }

        if let event = delta.latestTurnEvent {
            if AgentLifecyclePolicy.shouldStartTurnFromTranscript(
                source: session.source,
                status: session.status,
                turnEndedAt: session.turnEndedAt,
                hasProcessMonitor: hasProcessMonitor(for: delta.sessionId),
                latestTurnEvent: event
            ) {
                // A newer rollout task has begun even though TraeCLI omitted the
                // corresponding UserPromptSubmit hook. Clear the previous Stop latch
                // so the shared session state (left tab, status item, and details)
                // all return to the working animation immediately.
                session.status = .processing
                session.interrupted = false
                session.turnStartedAt = event.timestamp
                if !observedUserPrompt {
                    session.lastUserPromptAt = event.timestamp
                }
                session.turnEndedAt = nil
                session.currentTool = nil
                session.toolDescription = nil
                activeSessionId = delta.sessionId
                statusChanged = true
                mutated = true
            } else if (event.interrupted || !session.completionDeferredForBackgroundTasks),
                      AgentLifecyclePolicy.shouldCompleteTurnFromTranscript(
                source: session.source,
                status: session.status,
                activeSubagentCount: session.activeSubagentCount,
                isRemote: session.isRemote,
                turnStartedAt: session.turnStartedAt,
                latestTurnEvent: event
            ) {
                // Event-driven turn completion or interruption streamed directly
                // from `adeck-daemon`'s `/v1/agent-core/transcript/tail-stream`.
                // Interrupted turns omit `turnEndedAt` so no false completion fires.
                session.status = .idle
                session.interrupted = event.interrupted
                session.completionDeferredForBackgroundTasks = false
                session.currentTool = nil
                session.toolDescription = nil
                session.turnStartedAt = nil
                session.turnEndedAt = event.interrupted ? nil : event.timestamp
                forgetAntigravityToolCalls(delta.sessionId)
                statusChanged = true
                mutated = true
            }
        }

        if mutated {
            session.lastActivity = Date()
            sessions[delta.sessionId] = session
            if statusChanged {
                scheduleSave()
                refreshDerivedState()
            }
        }
    }

    /// Reads the tail of a transcript file via `adeck-daemon`'s canonical
    /// `/v1/agent-core/transcript/tail-scan` endpoint to recover any recent
    /// `/rename` (`custom-title`) or `ai-title` entry and whether it appeared
    /// after the last user prompt.
    private static func readTailTitleDelta(path: String) -> JSONLTailer.ScanResult.Delta {
        JSONLTailer.scanFileTail(path: path, tailBytes: 65_536)
    }

    // MARK: - Rollout / transcript disk-activity fallback

    /// Off-main fallback for sessions that cannot rely solely on hooks or an
    /// already-attached `JSONLTailer`:
    /// - Keeps `lastActivity` fresh for hook-sparse CLIs (`traecli`/`codex`) and
    ///   revives monitored idle sessions when a rollout grows without hooks.
    /// - Reconciles completion markers off the main thread for sessions whose
    ///   transcript was not yet attached when the turn ended (or native IDE
    ///   hosts without an attached tailer), eliminating main-thread disk I/O.
    func syncTranscriptDiskActivity() {
        guard transcriptActivityTask == nil else { return }

        let requests = sessions.compactMap { key, session -> TranscriptActivityRequest? in
            guard !session.isRemote else { return nil }
            let policy = AgentLifecyclePolicy.policy(for: session.source)
            let isActive = session.status == .processing || session.status == .running
            let isTailerAttached = session.transcriptPath.map {
                !$0.isEmpty && attachedTranscriptPaths[key] == $0
            } ?? false

            if isActive {
                // Active sessions with a live tailer attached only need periodic
                // mtime sync if their CLI is hook-sparse (traecli/codex) where
                // unmonitored silence timeouts apply.
                if !session.isNativeAppMode, isTailerAttached, policy.reliableStopHook {
                    return nil
                }
                guard session.isNativeAppMode
                    || policy.turnCompleteFromTranscript
                    || policy.allowDiskRevive else {
                    return nil
                }
                return TranscriptActivityRequest(sessionId: key, session: session)
            }

            // Idle sessions: skip completely once a turn ended or when disk revive
            // does not apply (zero idle disk I/O).
            guard session.status == .idle,
                  !session.awaitingNextPrompt,
                  hasProcessMonitor(for: key),
                  policy.allowDiskRevive else {
                return nil
            }
            return TranscriptActivityRequest(sessionId: key, session: session)
        }
        guard !requests.isEmpty else { return }

        let worker = Task.detached(priority: .utility) {
            requests.compactMap { request -> TranscriptActivityResult? in
                let session = request.session
                let policy = AgentLifecyclePolicy.policy(for: session.source)
                let resolvedPath = Self.resolveTranscriptPathOnDisk(
                    sessionId: request.sessionId,
                    session: session
                )

                var activity: Date?
                var completion: TranscriptTurnEvent?

                if session.isNativeAppMode {
                    if let resolvedPath {
                        activity = TurnCompletion.completionAndActivity(
                            source: session.source,
                            sessionId: request.sessionId,
                            transcriptPath: resolvedPath
                        ).activity
                    }
                    completion = Self.nativeAppFinishedTurnTimestamp(
                        sessionId: request.sessionId,
                        session: session
                    ).map { TranscriptTurnEvent(kind: .completed, timestamp: $0) }
                } else if let resolvedPath {
                    let probe = TurnCompletion.completionAndActivity(
                        source: session.source,
                        sessionId: request.sessionId,
                        transcriptPath: resolvedPath
                    )
                    activity = probe.activity
                    if policy.turnCompleteFromTranscript {
                        completion = probe.completion
                    }
                }

                guard activity != nil || completion != nil else { return nil }
                return TranscriptActivityResult(
                    sessionId: request.sessionId,
                    source: session.source,
                    path: resolvedPath,
                    activity: activity,
                    transcriptCompletion: completion
                )
            }
        }

        transcriptActivityTask = Task { [weak self] in
            let results = await worker.value
            guard let self else { return }
            defer { self.transcriptActivityTask = nil }
            guard !Task.isCancelled else { return }
            self.applyTranscriptDiskActivity(results)
        }
    }

    private func applyTranscriptDiskActivity(_ results: [TranscriptActivityResult]) {
        /// Only revive when the transcript was written very recently — proves the
        /// agent is mid-turn, not merely that a completed rollout still exists.
        let reviveWindow: TimeInterval = 90
        let nativeAppTerminalTurnSettleTime: TimeInterval = 3
        var statusChanged = false

        for result in results {
            guard let session = sessions[result.sessionId],
                  session.source == result.source else { continue }
            if let resultPath = result.path {
                if let currentPath = session.transcriptPath,
                   !currentPath.isEmpty,
                   currentPath != resultPath {
                    continue
                }
                if session.transcriptPath != resultPath {
                    sessions[result.sessionId]?.transcriptPath = resultPath
                    attachTranscriptTailerIfNeeded(sessionId: result.sessionId)
                }
            }

            let turnEnded = session.awaitingNextPrompt
            if let activity = result.activity,
               AgentLifecyclePolicy.shouldRefreshLastActivityFromDisk(
                   source: session.source,
                   turnEnded: turnEnded
               ), activity > session.lastActivity {
                sessions[result.sessionId]?.lastActivity = activity
            }

            guard let updated = sessions[result.sessionId] else { continue }
            let elapsed = -updated.lastActivity.timeIntervalSinceNow

            // Off-main completion fallback for active sessions whose Stop hook
            // was missed and whose tailer wasn't yet attached when the turn ended.
            let normalizedUpdatedSource = SessionSnapshot.normalizedSupportedSource(updated.source)
                ?? updated.source.lowercased()
            let canSettleFromDisk = updated.status == .processing
                || updated.status == .running
                || (updated.status == .waitingApproval
                    && result.transcriptCompletion?.interrupted == true
                    && normalizedUpdatedSource == "google-antigravity")
            if canSettleFromDisk,
               updated.activeSubagentCount == 0,
               (result.transcriptCompletion?.interrupted == true || !updated.completionDeferredForBackgroundTasks),
               !updated.isRemote,
               let completion = result.transcriptCompletion {
                let finishedAt = completion.timestamp
                if updated.isNativeAppMode {
                    if hasProcessMonitor(for: result.sessionId),
                       elapsed >= nativeAppTerminalTurnSettleTime,
                       finishedAt >= updated.lastActivity.addingTimeInterval(-1),
                       updated.turnStartedAt.map({ finishedAt >= $0 }) ?? true {
                        sessions[result.sessionId]?.status = .idle
                        sessions[result.sessionId]?.interrupted = completion.interrupted
                        sessions[result.sessionId]?.completionDeferredForBackgroundTasks = false
                        sessions[result.sessionId]?.currentTool = nil
                        sessions[result.sessionId]?.toolDescription = nil
                        sessions[result.sessionId]?.turnStartedAt = nil
                        sessions[result.sessionId]?.turnEndedAt = completion.interrupted ? nil : finishedAt
                        forgetAntigravityToolCalls(result.sessionId)
                        statusChanged = true
                        continue
                    }
                } else if AgentLifecyclePolicy.shouldIdleFinishedTranscript(
                    source: updated.source,
                    status: updated.status,
                    elapsed: elapsed,
                    transcriptSaysTurnFinished: true,
                    turnStartedAt: updated.turnStartedAt,
                    transcriptFinishedAt: finishedAt
                ) {
                    sessions[result.sessionId]?.status = .idle
                    sessions[result.sessionId]?.interrupted = completion.interrupted
                    sessions[result.sessionId]?.completionDeferredForBackgroundTasks = false
                    sessions[result.sessionId]?.currentTool = nil
                    sessions[result.sessionId]?.toolDescription = nil
                    sessions[result.sessionId]?.turnStartedAt = nil
                    sessions[result.sessionId]?.turnEndedAt = completion.interrupted ? nil : finishedAt
                    forgetAntigravityToolCalls(result.sessionId)
                    statusChanged = true
                    continue
                }
            }

            if let activity = result.activity,
               AgentLifecyclePolicy.shouldReviveFromDiskActivity(
                   source: updated.source,
                   status: updated.status,
                   turnEnded: updated.awaitingNextPrompt,
                   hasProcessMonitor: hasProcessMonitor(for: result.sessionId),
                   diskActivityAge: -activity.timeIntervalSinceNow,
                   reviveWindow: reviveWindow,
                   transcriptSaysTurnFinished: result.transcriptCompletion != nil
               ) {
                sessions[result.sessionId]?.status = .processing
                sessions[result.sessionId]?.interrupted = false
                sessions[result.sessionId]?.turnStartedAt = activity
                sessions[result.sessionId]?.currentTool = nil
                sessions[result.sessionId]?.toolDescription = nil
                statusChanged = true
            }
        }

        if statusChanged {
            scheduleSave()
            refreshDerivedState()
        }
    }

    /// On-disk activity signal for a session's transcript/rollout, queried from
    /// `adeck-daemon` (`max(file_mtime, latest_tail_timestamp)`).
    nonisolated static func transcriptDiskActivity(
        sessionId: String,
        session: SessionSnapshot
    ) -> (path: String, activity: Date)? {
        guard let path = resolveTranscriptPathOnDisk(sessionId: sessionId, session: session),
              let activity = TurnCompletion.completionAndActivity(
                  source: session.source,
                  sessionId: sessionId,
                  transcriptPath: path
              ).activity else {
            return nil
        }
        return (path, activity)
    }

    /// Prefer the hook-supplied path; otherwise resolve via `adeck-daemon`'s
    /// canonical `/v1/agent-core/transcript/locate` endpoint.
    nonisolated static func resolveTranscriptPathOnDisk(
        sessionId: String,
        session: SessionSnapshot
    ) -> String? {
        if let path = session.transcriptPath, !path.isEmpty,
           FileManager.default.fileExists(atPath: path) {
            return path
        }

        let lookupId: String
        switch session.source {
        case "google-antigravity", "agy":
            lookupId = session.providerSessionId ?? sessionId
        default:
            lookupId = sessionId
        }
        return AdeckDaemonStoreClient.locateTranscript(
            executorID: session.source,
            sessionID: lookupId,
            workspacePath: session.cwd
        )
    }

    nonisolated static func antigravityTranscriptPath(sessionId: String) -> String? {
        AdeckDaemonStoreClient.locateTranscript(
            executorID: "agy",
            sessionID: sessionId
        )
    }

    /// Resolve Cursor's transcript path via `adeck-daemon`'s canonical
    /// `/v1/agent-core/transcript/locate` endpoint so completion detection does
    /// not scan `~/.cursor/projects` in Swift.
    nonisolated static func cursorTranscriptPath(sessionId: String, cwd: String?) -> String? {
        AdeckDaemonStoreClient.locateTranscript(
            executorID: "cursor",
            sessionID: sessionId,
            workspacePath: cwd
        )
    }
}
