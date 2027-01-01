#if os(macOS)
import Foundation

/// Pure AdeckDaemon daemon backend communicating over the private local Unix
/// domain socket (`~/.adeck/daemon/control.sock`).
@MainActor
final class AdeckDaemonBackend {
    static let shared = AdeckDaemonBackend()

    private let client: AdeckDaemonClient
    private var activeRunsByConversationID: [String: AdeckDaemonRun] = [:]
    private var optimisticMessagesByConversationID: [String: [AdeckDaemonMessage]] = [:]
    private static let pinnedConversationsKey = "adeck.daemon.pinnedConversations.v1"

    private static func pinnedIDs() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: pinnedConversationsKey) ?? [])
    }

    private static func setPinned(_ pinned: Bool, for conversationID: String) {
        var ids = pinnedIDs()
        if pinned {
            ids.insert(conversationID)
        } else {
            ids.remove(conversationID)
        }
        UserDefaults.standard.set(Array(ids).sorted(), forKey: pinnedConversationsKey)
    }

    init(client: AdeckDaemonClient = .shared) {
        self.client = client
    }

    private func ensureDaemonReady() async throws {
        let ok = await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 5.0)
        guard ok else {
            throw RemoteAPIError(code: "adeck_daemon_unavailable", status: 503)
        }
    }

    func loadConversations(limit: Int = 100, deviceID: String = "local") async throws -> [AdeckDaemonConversationSummary] {
        try await ensureDaemonReady()
        let sessions = try await client.listSessions(limit: limit)
        let pinned = Self.pinnedIDs()
        return sessions
            .map {
                Self.summary(
                    from: $0,
                    deviceID: deviceID,
                    activeRun: activeRunsByConversationID[$0.id],
                    pinned: pinned.contains($0.id)
                )
            }
            .sorted { lhs, rhs in
                if lhs.pinned != rhs.pinned { return lhs.pinned && !rhs.pinned }
                return (lhs.updatedAt ?? "") > (rhs.updatedAt ?? "")
            }
    }

    func loadConversationSnapshot(conversationID: String? = nil, deviceID: String = "local") async throws -> AdeckDaemonConversationSnapshot {
        try await ensureDaemonReady()
        let targetID: String
        if let conversationID, !conversationID.isEmpty {
            targetID = conversationID
        } else {
            let sessions = try await client.listSessions(limit: 1)
            if let first = sessions.first {
                targetID = first.id
            } else {
                return try await createConversation(title: nil, deviceID: deviceID)
            }
        }
        let detail = try await client.fetchSessionDetail(id: targetID)
        let activeRun = activeRunsByConversationID[detail.session.id]
        let livePartial = AdeckDaemonRuntime.shared.syncActiveRunSnapshot(for: detail.session.id)?.partialTranscript
        return Self.snapshot(
            from: detail,
            deviceID: deviceID,
            activeRun: activeRun,
            optimisticMessages: optimisticMessagesByConversationID[detail.session.id] ?? [],
            livePartialTranscript: livePartial,
            pinned: Self.pinnedIDs().contains(detail.session.id)
        )
    }

    func createConversation(
        title: String? = nil,
        agentID: String? = nil,
        workspace: String? = nil,
        executor: String? = nil,
        targetID: String? = nil,
        deviceID: String = "local"
    ) async throws -> AdeckDaemonConversationSnapshot {
        try await ensureDaemonReady()
        let key = "mac:\(UUID().uuidString.lowercased())"
        let settings = AdeckDaemonSettings.shared
        let bot = agentID.flatMap { AdeckDaemonStore.shared.bot(forID: $0) }
        let effectiveWorkspace = workspace
            ?? bot?.defaultWorkspace?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
            ?? settings.effectiveWorkingDirectoryURL.path
        let effectiveExecutor = executor
            ?? bot?.defaultExecutor?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
            ?? settings.driverEngineID
        let effectiveTargetID = targetID
            ?? bot?.defaultTargetID?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        let effectiveAgentID = agentID?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil ?? "assistant"
        let session = try await client.ensureSession(
            sessionKey: key,
            title: title,
            workspace: effectiveWorkspace,
            executor: effectiveExecutor,
            agentID: effectiveAgentID,
            targetID: effectiveTargetID
        )
        return Self.snapshot(
            from: AdeckDaemonClient.DaemonSessionDetail(session: session, messages: []),
            deviceID: deviceID,
            activeRun: nil,
            optimisticMessages: [],
            livePartialTranscript: nil,
            pinned: false
        )
    }

    func updateConversation(
        conversationID: String,
        title: String?? = nil,
        pinned: Bool? = nil,
        deviceID: String = "local"
    ) async throws -> AdeckDaemonConversationSummary {
        try await ensureDaemonReady()
        if let pinned {
            Self.setPinned(pinned, for: conversationID)
        }
        let updated: AdeckDaemonClient.DaemonSession
        if let title {
            let nextTitle = title ?? ""
            updated = try await client.updateSessionTitle(id: conversationID, title: nextTitle)
        } else {
            updated = try await client.fetchSessionDetail(id: conversationID).session
        }
        return Self.summary(
            from: updated,
            deviceID: deviceID,
            activeRun: activeRunsByConversationID[updated.id],
            pinned: Self.pinnedIDs().contains(updated.id)
        )
    }

    func deleteConversation(conversationID: String) async throws -> AdeckDaemonConversationDeleteResult {
        try await ensureDaemonReady()
        activeRunsByConversationID.removeValue(forKey: conversationID)
        optimisticMessagesByConversationID.removeValue(forKey: conversationID)
        Self.setPinned(false, for: conversationID)
        let deleted = try await client.deleteSession(id: conversationID)
        return AdeckDaemonConversationDeleteResult(
            deleted: deleted,
            id: conversationID
        )
    }

    func submitMessage(
        text: String,
        operationID: String,
        expectedVersion: Int,
        conversationID: String? = nil,
        agentID: String? = nil,
        executionOverrides: AdeckDaemonTurnExecutionOverrides? = nil
    ) async throws -> AdeckDaemonSubmission {
        try await ensureDaemonReady()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw RemoteAPIError(code: "empty_message", status: 400)
        }

        let targetID: String
        let resolvedAgentID: String?
        if let conversationID, !conversationID.isEmpty {
            targetID = conversationID
            resolvedAgentID = agentID
                ?? AdeckDaemonStore.shared.cachedSnapshot(for: conversationID)?.agentID
                ?? AdeckDaemonStore.shared.sessions.first(where: { $0.id == conversationID })?.agentID
        } else {
            let botID = agentID ?? AdeckDaemonStore.shared.selectedBotID
            let created = try await createConversation(
                title: String(trimmed.prefix(48)),
                agentID: botID
            )
            targetID = created.id
            resolvedAgentID = created.agentID ?? botID
        }

        if activeRunsByConversationID[targetID]?.state.isActive == true {
            throw RemoteAPIError(code: "bot_busy", status: 409)
        }

        let now = ISO8601DateFormatter().string(from: Date())
        let runID = UUID().uuidString.lowercased()
        let userMessage = AdeckDaemonMessage(
            id: "optimistic-\(operationID)",
            runID: runID,
            ordinal: 1,
            role: .user,
            content: trimmed,
            status: .pending,
            revision: 1,
            clientOperationID: operationID,
            createdAt: now,
            updatedAt: now
        )
        let assistantMessageID = UUID().uuidString.lowercased()
        let run = AdeckDaemonRun(
            id: runID,
            userMessageID: userMessage.id,
            assistantMessageID: assistantMessageID,
            state: .running,
            submissionOperationID: operationID,
            dispatchGeneration: 1,
            errorCode: nil,
            createdAt: now,
            updatedAt: now,
            startedAt: now,
            finishedAt: nil
        )

        activeRunsByConversationID[targetID] = run
        optimisticMessagesByConversationID[targetID] = [userMessage]

        Task {
            await AdeckDaemonRuntime.shared.runTurn(
                conversationID: targetID,
                runID: runID,
                userMessage: trimmed,
                agentID: resolvedAgentID,
                executionOverrides: executionOverrides,
                operationID: operationID
            )
        }

        return AdeckDaemonSubmission(
            conversationID: targetID,
            version: expectedVersion + 1,
            run: run,
            userMessage: userMessage,
            assistantMessage: nil,
            deduplicated: false
        )
    }

    func cancelRun(conversationID: String, runID: String) async throws {
        await AdeckDaemonRuntime.shared.stop(conversationID: conversationID)
        clearActiveRun(conversationID: conversationID)
    }

    func clearActiveRun(conversationID: String) {
        activeRunsByConversationID.removeValue(forKey: conversationID)
        optimisticMessagesByConversationID.removeValue(forKey: conversationID)
    }

    // MARK: - Mapping

    static func daemonActiveRunState(
        from session: AdeckDaemonClient.DaemonSession
    ) -> AdeckDaemonRunState? {
        if let raw = session.activeRunState?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let parsed = AdeckDaemonRunState(rawValue: raw) {
            return parsed
        }
        return session.hasActiveRun == true ? .running : nil
    }

    static func summary(
        from session: AdeckDaemonClient.DaemonSession,
        deviceID: String,
        activeRun: AdeckDaemonRun?,
        pinned: Bool
    ) -> AdeckDaemonConversationSummary {
        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let daemonRunState = daemonActiveRunState(from: session)
        let effectiveRunState = activeRun?.state ?? daemonRunState
        let effectiveHasActiveRun = (activeRun?.state.isActive == true)
            || (session.hasActiveRun == true)
            || (effectiveRunState?.isActive == true)
        return AdeckDaemonConversationSummary(
            id: session.id,
            deviceID: deviceID,
            title: title.isEmpty ? nil : title,
            preview: session.defaultWorkspace ?? "",
            messageCount: 0,
            hasActiveRun: effectiveHasActiveRun,
            activeRunState: effectiveRunState,
            adeckDaemonProjectID: nil,
            pinned: pinned,
            createdAt: session.createdAt,
            updatedAt: session.updatedAt,
            channelKind: session.channelKind,
            workspacePath: session.defaultWorkspace,
            executorID: session.defaultExecutor,
            targetID: session.defaultTargetID,
            coordinatorCLISessionID: session.coordinatorCLISessionID,
            agentID: session.agentID,
            channelID: session.channelID,
            sessionKey: session.sessionKey
        )
    }

    static func snapshot(
        from detail: AdeckDaemonClient.DaemonSessionDetail,
        deviceID: String,
        activeRun: AdeckDaemonRun?,
        optimisticMessages: [AdeckDaemonMessage],
        livePartialTranscript: String?,
        pinned: Bool
    ) -> AdeckDaemonConversationSnapshot {
        var messages: [AdeckDaemonMessage] = detail.messages.enumerated().map { idx, msg in
            let role: AdeckDaemonMessageRole = switch msg.role {
            case "user": .user
            case "assistant": .assistant
            default: .system
            }
            let activities: [AdeckDaemonToolActivity] = (msg.metadata?.activities ?? []).map { act in
                AdeckDaemonToolActivity(
                    id: act.id,
                    name: act.name,
                    input: act.input,
                    output: act.output,
                    hasOutput: act.hasOutput,
                    status: act.status,
                    timestampSecs: act.timestampSecs,
                    checklistMeta: act.checklistMeta
                )
            }
            let diffs: [AdeckDaemonCodeDiff] = msg.metadata?.diffs ?? []
            let responseSegments: [AdeckDaemonResponseSegment] = msg.metadata?.responses ?? []
            let usage: AdeckDaemonTokenUsage? = msg.metadata?.usage.map { raw in
                AdeckDaemonTokenUsage(
                    inputTokens: raw.inputTokens,
                    outputTokens: raw.outputTokens,
                    cachedInputTokens: raw.cachedInputTokens,
                    cacheWriteTokens: raw.cacheWriteTokens,
                    lastTurnInputTokens: raw.lastTurnInputTokens,
                    lastTurnCachedInputTokens: raw.lastTurnCachedInputTokens,
                    contextWindow: raw.contextWindow,
                    model: raw.model,
                    reportsCache: raw.reportsCache
                )
            }
            return AdeckDaemonMessage(
                id: msg.id,
                runID: msg.turnID,
                ordinal: idx + 1,
                role: role,
                content: msg.content,
                status: .final,
                revision: 1,
                clientOperationID: msg.metadata?.clientOperationID,
                createdAt: msg.createdAt,
                updatedAt: msg.createdAt,
                activities: activities,
                diffs: diffs,
                responseSegments: responseSegments,
                usage: usage,
                turnStartedAtSecs: msg.metadata?.turnStartedAtSecs,
                turnEndedAtSecs: msg.metadata?.turnEndedAtSecs
            )
        }

        // Append optimistic user message while the Rust turn is still in flight
        // if it hasn't been persisted into SQLite yet.
        for pending in optimisticMessages {
            let trimmedPending = pending.content.trimmingCharacters(in: .whitespacesAndNewlines)
            let matchedByOpID = pending.clientOperationID.map { opID in
                !opID.isEmpty && messages.contains { $0.clientOperationID == opID }
            } ?? false
            let matchedAtTail = messages.last.map { last in
                last.role == pending.role
                    && last.content.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedPending
            } ?? false
            if !matchedByOpID && !matchedAtTail {
                messages.append(AdeckDaemonMessage(
                    id: pending.id,
                    runID: pending.runID,
                    ordinal: messages.count + 1,
                    role: pending.role,
                    content: pending.content,
                    status: pending.status,
                    revision: pending.revision,
                    clientOperationID: pending.clientOperationID,
                    createdAt: pending.createdAt,
                    updatedAt: pending.updatedAt
                ))
            }
        }

        // Overlay live streaming assistant transcript for remote E2EE clients mid-turn.
        if let activeRun, activeRun.state.isActive,
           let partial = livePartialTranscript, !partial.isEmpty {
            let now = ISO8601DateFormatter().string(from: Date())
            messages.append(AdeckDaemonMessage(
                id: activeRun.assistantMessageID,
                runID: activeRun.id,
                ordinal: messages.count + 1,
                role: .assistant,
                content: partial,
                status: .streaming,
                revision: max(1, partial.count),
                clientOperationID: nil,
                createdAt: activeRun.startedAt ?? now,
                updatedAt: now
            ))
        }

        let resolvedActiveRun: AdeckDaemonRun? = activeRun ?? {
            guard let daemonState = daemonActiveRunState(from: detail.session),
                  daemonState.isActive else {
                return nil
            }
            let timestamp = detail.session.updatedAt
                ?? detail.session.createdAt
                ?? ISO8601DateFormatter().string(from: Date())
            return AdeckDaemonRun(
                id: "daemon-\(detail.session.id)",
                userMessageID: "",
                assistantMessageID: "",
                state: daemonState,
                submissionOperationID: "",
                dispatchGeneration: 1,
                errorCode: nil,
                createdAt: timestamp,
                updatedAt: timestamp,
                startedAt: timestamp,
                finishedAt: nil
            )
        }()

        let liveTranscriptTurn: AdeckDaemonLiveTranscriptTurn? = detail.liveTranscriptTurn.map { live in
            AdeckDaemonLiveTranscriptTurn(
                turnID: live.turnID,
                startedAtSecs: live.startedAtSecs,
                activities: live.activities.map { act in
                    AdeckDaemonToolActivity(
                        id: act.id,
                        name: act.name,
                        input: act.input,
                        output: act.output,
                        hasOutput: act.hasOutput,
                        status: act.status,
                        timestampSecs: act.timestampSecs,
                        checklistMeta: act.checklistMeta
                    )
                },
                diffs: live.diffs,
                responseSegments: live.responses
            )
        }

        let title = detail.session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return AdeckDaemonConversationSnapshot(
            id: detail.session.id,
            deviceID: deviceID,
            title: title.isEmpty ? nil : title,
            version: max(1, messages.count),
            latestEventSequence: messages.count,
            messages: messages,
            activeRun: resolvedActiveRun,
            actions: [],
            plan: nil,
            adeckDaemonProjectID: nil,
            host: AdeckDaemonHostStatus(online: true, supported: true),
            pinned: pinned,
            createdAt: detail.session.createdAt,
            updatedAt: detail.session.updatedAt,
            agentID: detail.session.agentID,
            channelID: detail.session.channelID,
            channelKind: detail.session.channelKind,
            transcriptAgentID: detail.session.transcriptAgentID,
            transcriptPath: detail.session.transcriptPath,
            liveTranscriptTurn: liveTranscriptTurn
        )
    }

    static let remoteRPCSnapshotMaxBytes = 512 * 1024
    static let remoteRPCMaxSingleMessageBytes = 256 * 1024

    /// Produces a compact snapshot for remote E2EE device RPC clients (e.g. iOS) by
    /// stripping desktop-only heavy transcript metadata (`activities`, `diffs`,
    /// `responseSegments`, `usage`, `liveTranscriptTurn`) and keeping the newest tail
    /// window within `maxBytes` so Base64 E2EE splice and P2P frames never overflow.
    static func compactedForRemoteRPC(
        _ snapshot: AdeckDaemonConversationSnapshot,
        includeRichMetadata: Bool = false,
        maxBytes: Int = remoteRPCSnapshotMaxBytes
    ) -> AdeckDaemonConversationSnapshot {
        guard !includeRichMetadata else { return snapshot }
        let budget = max(8 * 1024, maxBytes)
        var selected: [AdeckDaemonMessage] = []
        selected.reserveCapacity(snapshot.messages.count)
        var approxBytes = 0

        for message in snapshot.messages.reversed() {
            let trimmedContent: String
            if message.content.utf8.count > remoteRPCMaxSingleMessageBytes {
                let prefix = String(
                    decoding: message.content.utf8.prefix(remoteRPCMaxSingleMessageBytes),
                    as: UTF8.self
                )
                trimmedContent = prefix + "\n\n…"
            } else {
                trimmedContent = message.content
            }
            let lean = AdeckDaemonMessage(
                id: message.id,
                runID: message.runID,
                ordinal: message.ordinal,
                role: message.role,
                content: trimmedContent,
                status: message.status,
                revision: message.revision,
                clientOperationID: message.clientOperationID,
                createdAt: message.createdAt,
                updatedAt: message.updatedAt
            )
            // Approximate JSON footprint per lean message (content UTF-8 + ~220B keys/metadata).
            let entryBytes = trimmedContent.utf8.count + 220
            if !selected.isEmpty && approxBytes + entryBytes > budget {
                break
            }
            approxBytes += entryBytes
            selected.append(lean)
        }

        selected.reverse()
        return AdeckDaemonConversationSnapshot(
            id: snapshot.id,
            deviceID: snapshot.deviceID,
            title: snapshot.title,
            version: snapshot.version,
            latestEventSequence: snapshot.latestEventSequence,
            messages: selected,
            activeRun: snapshot.activeRun,
            actions: snapshot.actions,
            plan: nil,
            adeckDaemonProjectID: snapshot.adeckDaemonProjectID,
            host: snapshot.host,
            pinned: snapshot.pinned,
            pinnedAt: snapshot.pinnedAt,
            createdAt: snapshot.createdAt,
            updatedAt: snapshot.updatedAt,
            agentID: snapshot.agentID,
            channelID: snapshot.channelID,
            channelKind: snapshot.channelKind,
            transcriptAgentID: nil,
            transcriptPath: nil,
            liveTranscriptTurn: nil
        )
    }
}

private extension String {
    var nonEmptyOrNil: String? {
        isEmpty ? nil : self
    }
}

#endif
