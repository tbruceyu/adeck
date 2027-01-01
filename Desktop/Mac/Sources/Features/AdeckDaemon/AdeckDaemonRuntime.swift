#if os(macOS)
import Foundation
import OSLog

/// Thin actor bridging Adeck's AdeckDaemon UI to the standalone headless Rust
/// `adeck-daemon` daemon (`POST /v1/sessions/{id}/turns` + `/v1/dispatches`).
actor AdeckDaemonRuntime {
    static let shared = AdeckDaemonRuntime()
    private static let logger = Logger(subsystem: "dev.adeck.mac", category: "AdeckDaemon")

    struct ActiveRunSyncSnapshot: Equatable, Sendable {
        let conversationID: String
        let runID: String
        let isLocal: Bool
        let userMessageText: String
        let partialTranscript: String
        let planSubmitted: Bool
    }

    private final class SyncStateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var snapshots: [String: ActiveRunSyncSnapshot] = [:]

        var hasActiveRun: Bool {
            lock.withLock { !snapshots.isEmpty }
        }

        var activeConversationIDs: Set<String> {
            lock.withLock { Set(snapshots.keys) }
        }

        var activeCount: Int {
            lock.withLock { snapshots.count }
        }

        func isRunning(conversationID: String) -> Bool {
            lock.withLock { snapshots[conversationID] != nil }
        }

        func currentSnapshot(for conversationID: String) -> ActiveRunSyncSnapshot? {
            lock.withLock { snapshots[conversationID] }
        }

        func anySnapshot() -> ActiveRunSyncSnapshot? {
            lock.withLock { snapshots.values.first }
        }

        func setSnapshot(_ value: ActiveRunSyncSnapshot?, for conversationID: String) {
            lock.withLock {
                if let value {
                    snapshots[conversationID] = value
                } else {
                    snapshots.removeValue(forKey: conversationID)
                }
            }
        }

        func clearAll() {
            lock.withLock { snapshots.removeAll() }
        }
    }

    private struct RemoteDispatchContext {
        let conversationID: String
        let runID: String
        var dispatchGeneration: Int
        var lease: String
        var sessionGeneration: Int
        var nextHostSequence: Int
        var sessionID: String?
        var lastSentContent: String = ""
        var lastOutputSentAt: Date = .distantPast
        var terminalFrameSent: Bool = false
    }

    private struct ActiveRunEntry {
        let conversationID: String
        let runID: String
        let agentID: String?
        var daemonSessionID: String?
        var remoteContext: RemoteDispatchContext?
        var task: Task<Void, Never>?
    }

    private static let maxRemoteOutputLength = 260_000
    private static let remoteOutputMinInterval: TimeInterval = 0.12

    private let syncState = SyncStateBox()
    private var activeRunsByConversationID: [String: ActiveRunEntry] = [:]

    nonisolated var hasActiveRunSync: Bool {
        syncState.hasActiveRun
    }

    nonisolated var activeConversationIDsSync: Set<String> {
        syncState.activeConversationIDs
    }

    nonisolated var activeRunCountSync: Int {
        syncState.activeCount
    }

    nonisolated func isRunningSync(conversationID: String) -> Bool {
        syncState.isRunning(conversationID: conversationID)
    }

    nonisolated var activeProcessPIDsSync: Set<pid_t> {
        if let pid = AdeckDaemonSupervisor.shared.currentDaemonPIDSync, pid > 0 {
            return [pid]
        }
        return []
    }

    nonisolated func syncActiveRunSnapshot() -> ActiveRunSyncSnapshot? {
        syncState.anySnapshot()
    }

    nonisolated func syncActiveRunSnapshot(for conversationID: String) -> ActiveRunSyncSnapshot? {
        syncState.currentSnapshot(for: conversationID)
    }

    nonisolated func terminateSyncForShutdown() {
        syncState.clearAll()
    }

    func handle(_ dispatch: AdeckDaemonDispatch) async {
        switch dispatch.kind {
        case .start:
            if var entry = activeRunsByConversationID[dispatch.conversationID],
               entry.runID == dispatch.runID {
                // Reconcile or duplicate delivery for an already-executing run:
                // refresh the server fence without restarting the turn.
                var ctx = entry.remoteContext ?? RemoteDispatchContext(
                    conversationID: dispatch.conversationID,
                    runID: dispatch.runID,
                    dispatchGeneration: dispatch.dispatchGeneration,
                    lease: dispatch.lease,
                    sessionGeneration: dispatch.sessionGeneration,
                    nextHostSequence: dispatch.nextHostSequence,
                    sessionID: dispatch.sessionID
                )
                ctx.dispatchGeneration = dispatch.dispatchGeneration
                ctx.lease = dispatch.lease
                ctx.sessionGeneration = dispatch.sessionGeneration
                ctx.nextHostSequence = dispatch.nextHostSequence
                if let sessionID = dispatch.sessionID, !sessionID.isEmpty {
                    ctx.sessionID = sessionID
                }
                entry.remoteContext = ctx
                activeRunsByConversationID[dispatch.conversationID] = entry
                await sendActiveRemoteFrame(
                    conversationID: dispatch.conversationID,
                    runID: dispatch.runID,
                    type: "bot_run_accepted"
                )
                if let partial = syncState.currentSnapshot(for: dispatch.conversationID)?.partialTranscript,
                   !partial.isEmpty {
                    await maybeSendRemoteOutput(
                        conversationID: dispatch.conversationID,
                        runID: dispatch.runID,
                        content: partial,
                        force: true
                    )
                }
                return
            }

            if dispatch.reconcile {
                // The server asked us to reconcile a run that is no longer active in memory
                // (for example after a Mac restart). Release the server lock cleanly.
                await sendOneShotRemoteFrame(
                    dispatch: dispatch,
                    type: "bot_run_failed",
                    extra: ["error_code": "adeck_daemon_host_state_lost"]
                )
                await MainActor.run {
                    RemoteAccessController.shared.notifyMobileAdeckDaemonRunEnded(runID: dispatch.runID)
                }
                return
            }

            guard let text = dispatch.userMessage,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                await sendOneShotRemoteFrame(
                    dispatch: dispatch,
                    type: "bot_run_failed",
                    extra: ["error_code": "adeck_daemon_empty_message"]
                )
                await MainActor.run {
                    RemoteAccessController.shared.notifyMobileAdeckDaemonRunEnded(runID: dispatch.runID)
                }
                return
            }

            let remoteContext = RemoteDispatchContext(
                conversationID: dispatch.conversationID,
                runID: dispatch.runID,
                dispatchGeneration: dispatch.dispatchGeneration,
                lease: dispatch.lease,
                sessionGeneration: dispatch.sessionGeneration,
                nextHostSequence: dispatch.nextHostSequence,
                sessionID: dispatch.sessionID
            )
            await runTurn(
                conversationID: dispatch.conversationID,
                runID: dispatch.runID,
                userMessage: text,
                agentID: nil,
                executionOverrides: nil,
                remoteContext: remoteContext
            )

        case .cancel:
            if var entry = activeRunsByConversationID[dispatch.conversationID],
               entry.runID == dispatch.runID {
                // Refresh fence so the terminal leader_run_canceled frame matches the
                // latest dispatch generation and lease issued for the cancel request.
                if var ctx = entry.remoteContext, ctx.runID == dispatch.runID {
                    ctx.dispatchGeneration = dispatch.dispatchGeneration
                    ctx.lease = dispatch.lease
                    ctx.sessionGeneration = dispatch.sessionGeneration
                    ctx.nextHostSequence = dispatch.nextHostSequence
                    entry.remoteContext = ctx
                } else {
                    entry.remoteContext = RemoteDispatchContext(
                        conversationID: dispatch.conversationID,
                        runID: dispatch.runID,
                        dispatchGeneration: dispatch.dispatchGeneration,
                        lease: dispatch.lease,
                        sessionGeneration: dispatch.sessionGeneration,
                        nextHostSequence: dispatch.nextHostSequence,
                        sessionID: dispatch.sessionID
                    )
                }
                activeRunsByConversationID[dispatch.conversationID] = entry
                if let task = entry.task {
                    task.cancel()
                } else {
                    await sendActiveRemoteFrame(
                        conversationID: dispatch.conversationID,
                        runID: dispatch.runID,
                        type: "bot_run_canceled",
                        isTerminal: true
                    )
                    await finishTurn(
                        conversationID: dispatch.conversationID,
                        runID: dispatch.runID,
                        errorMessage: nil,
                        canceled: true
                    )
                }
            } else {
                // Acknowledge cancellation for a run no longer executing on this host.
                await sendOneShotRemoteFrame(
                    dispatch: dispatch,
                    type: "bot_run_canceled"
                )
                await MainActor.run {
                    RemoteAccessController.shared.notifyMobileAdeckDaemonRunEnded(runID: dispatch.runID)
                }
            }
        }
    }

    func runTurn(
        conversationID: String,
        runID: String,
        userMessage: String,
        agentID: String? = nil,
        executionOverrides: AdeckDaemonTurnExecutionOverrides? = nil,
        operationID: String? = nil
    ) async {
        await runTurn(
            conversationID: conversationID,
            runID: runID,
            userMessage: userMessage,
            agentID: agentID,
            executionOverrides: executionOverrides,
            operationID: operationID,
            remoteContext: nil
        )
    }

    private func runTurn(
        conversationID: String,
        runID: String,
        userMessage: String,
        agentID: String?,
        executionOverrides: AdeckDaemonTurnExecutionOverrides?,
        operationID: String? = nil,
        remoteContext: RemoteDispatchContext?
    ) async {
        // Cancel only a prior in-flight turn on the SAME conversation so a Bot can
        // handle multiple independent sessions simultaneously.
        activeRunsByConversationID[conversationID]?.task?.cancel()

        syncState.setSnapshot(
            ActiveRunSyncSnapshot(
                conversationID: conversationID,
                runID: runID,
                isLocal: remoteContext == nil,
                userMessageText: userMessage,
                partialTranscript: "",
                planSubmitted: false
            ),
            for: conversationID
        )

        var entry = ActiveRunEntry(
            conversationID: conversationID,
            runID: runID,
            agentID: agentID,
            daemonSessionID: nil,
            remoteContext: remoteContext,
            task: nil
        )
        let task = Task { [weak self] in
            guard let self else { return }
            await self.executeRustTurn(
                conversationID: conversationID,
                runID: runID,
                userMessage: userMessage,
                explicitAgentID: agentID,
                executionOverrides: executionOverrides,
                operationID: operationID,
                isRemote: remoteContext != nil
            )
        }
        entry.task = task
        activeRunsByConversationID[conversationID] = entry
    }

    func stop() async {
        let activeIDs = Array(activeRunsByConversationID.keys)
        for convID in activeIDs {
            await stop(conversationID: convID)
        }
        syncState.clearAll()
    }

    func stop(conversationID: String) async {
        guard let entry = activeRunsByConversationID.removeValue(forKey: conversationID) else {
            // Turn was initiated outside the macOS desktop composer (e.g. Cron,
            // Feishu/WeChat channel, Mobile/Remote, CLI, or a pre-restart run).
            // Stop server-side coordinator turns, dispatches, and open permission
            // attentions, then clear the external streaming slot immediately.
            syncState.setSnapshot(nil, for: conversationID)
            _ = try? await AdeckDaemonClient.shared.stopSessionTurn(sessionID: conversationID)
            await cancelActiveRustDispatches(sessionID: conversationID)
            await MainActor.run {
                let externalRunID = "external-\(conversationID)"
                if let activeRunID = AdeckDaemonStore.shared.streamingBuffer.activeRunID(for: conversationID) {
                    AdeckDaemonStore.shared.streamingBuffer.clear(
                        conversationID: conversationID,
                        runID: activeRunID
                    )
                }
                AdeckDaemonStore.shared.streamingBuffer.clear(
                    conversationID: conversationID,
                    runID: externalRunID
                )
                AdeckDaemonBackend.shared.clearActiveRun(conversationID: conversationID)
                AdeckDaemonStore.shared.runtimeDidFinish(
                    conversationID: conversationID,
                    runID: externalRunID,
                    canceled: true
                )
            }
            return
        }
        let daemonSessionID = entry.daemonSessionID ?? conversationID
        entry.task?.cancel()
        syncState.setSnapshot(nil, for: conversationID)
        _ = try? await AdeckDaemonClient.shared.stopSessionTurn(sessionID: daemonSessionID)
        if let ctx = entry.remoteContext, !ctx.terminalFrameSent {
            var frame: [String: Any] = [
                "type": "bot_run_canceled",
                "conversation_id": ctx.conversationID,
                "run_id": ctx.runID,
                "dispatch_generation": ctx.dispatchGeneration,
                "lease": ctx.lease,
                "host_sequence": ctx.nextHostSequence,
            ]
            frame["conversation_id"] = ctx.conversationID
            await MainActor.run {
                RemoteAccessController.shared.sendAdeckDaemonFrame(frame)
            }
        }
        await cancelActiveRustDispatches(sessionID: daemonSessionID)
        await MainActor.run {
            RemoteAccessController.shared.publishBotDeviceEvent(
                conversationID: conversationID,
                runID: entry.runID,
                content: nil,
                status: "canceled"
            )
            RemoteAccessController.shared.notifyMobileAdeckDaemonRunEnded(runID: entry.runID)
            AdeckDaemonStore.shared.streamingBuffer.clear(
                conversationID: conversationID,
                runID: entry.runID
            )
            AdeckDaemonBackend.shared.clearActiveRun(conversationID: conversationID)
            AdeckDaemonStore.shared.runtimeDidFinish(
                conversationID: conversationID,
                runID: entry.runID,
                canceled: true
            )
        }
    }

    func stopRemoteRuns() async {
        // AdeckDaemon runs locally in the Rust daemon and is unaffected by Remote Access logout.
    }

    private func executeRustTurn(
        conversationID: String,
        runID: String,
        userMessage: String,
        explicitAgentID: String?,
        executionOverrides: AdeckDaemonTurnExecutionOverrides?,
        operationID: String?,
        isRemote: Bool
    ) async {
        let client = AdeckDaemonClient.shared
        let (resolvedAgentID, driverID, modelID, reasoningEffort, permissionMode, workspacePath) = await MainActor.run {
            let settings = AdeckDaemonSettings.shared
            let store = AdeckDaemonStore.shared
            let sessionSummary = store.sessions.first(where: { $0.id == conversationID })
            let cachedSnap = store.cachedSnapshot(for: conversationID)
            let candidateBotID = [
                explicitAgentID,
                cachedSnap?.agentID,
                sessionSummary?.agentID,
            ]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty }) ?? "assistant"
            let bot = store.bot(forID: candidateBotID)

            let explicitWorkspace = store.launcherWorkspace(for: conversationID)
            let sessionWorkspace = sessionSummary?.effectiveWorkspacePath
            let botWorkspace = bot?.defaultWorkspace?.trimmingCharacters(in: .whitespacesAndNewlines)
            let focusedPwd = TerminalController.preferredParent?.focusedSurface?.effectivePwd
            let workspace = explicitWorkspace
                ?? sessionWorkspace
                ?? (botWorkspace?.isEmpty == false ? botWorkspace : nil)
                ?? (focusedPwd?.isEmpty == false ? focusedPwd : nil)
                ?? settings.effectiveWorkingDirectoryURL.path

            let effective = settings.effectiveExecutionSettings(for: bot)
            let overrideCLI = executionOverrides?.coordinatorCLI?.trimmingCharacters(in: .whitespacesAndNewlines)
            let driver = (overrideCLI?.isEmpty == false ? overrideCLI : nil)
                ?? effective.agent.id

            let overrideModel = executionOverrides?.model?.trimmingCharacters(in: .whitespacesAndNewlines)
            let model: String? = {
                if let overrideModel {
                    return overrideModel.isEmpty ? nil : overrideModel
                }
                return effective.modelID.isEmpty ? nil : effective.modelID
            }()

            let overrideEffort = executionOverrides?.reasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effort: String? = {
                if let overrideEffort {
                    return overrideEffort.isEmpty ? nil : overrideEffort
                }
                return effective.reasoningEffort?.rawValue
            }()

            let overridePermission = executionOverrides?.permissionMode?.trimmingCharacters(in: .whitespacesAndNewlines)
            let permMode = (overridePermission?.isEmpty == false ? overridePermission : nil)
                ?? effective.permissionMode.rawValue

            return (candidateBotID, driver, model, effort, permMode, workspace)
        }

        if isRemote {
            await sendActiveRemoteFrame(
                conversationID: conversationID,
                runID: runID,
                type: "bot_run_accepted"
            )
        }

        let ready = await MainActor.run { AdeckDaemonSupervisor.shared }
            .ensureRunning(timeout: 5.0)
        guard ready else {
            if isRemote {
                await sendActiveRemoteFrame(
                    conversationID: conversationID,
                    runID: runID,
                    type: "bot_run_failed",
                    extra: ["error_code": "adeck_daemon_unavailable"],
                    isTerminal: true
                )
            }
            await finishTurn(
                conversationID: conversationID,
                runID: runID,
                errorMessage: String(localized: "Local Adeck Daemon service is unavailable.")
            )
            return
        }

        await MainActor.run {
            AdeckDaemonStore.shared.streamingBuffer.begin(
                conversationID: conversationID,
                runID: runID
            )
            AdeckDaemonStore.shared.streamingBuffer.setStatus(
                String(localized: "Thinking…"),
                conversationID: conversationID,
                runID: runID
            )
        }

        var accumulated = ""
        do {
            try Task.checkCancellation()

            // Remote mobile conversations carry a server-side conversation UUID that does
            // not yet exist in the local Rust AdeckDaemon daemon. Resolve or create a stable
            // daemon session keyed by `remote:<conversationID>` and sync its ID back.
            let daemonSessionID: String
            if isRemote {
                let ensured = try await client.ensureSession(
                    sessionKey: "remote:\(conversationID)",
                    title: String(userMessage.prefix(48)),
                    workspace: workspacePath,
                    executor: driverID,
                    agentID: resolvedAgentID
                )
                daemonSessionID = ensured.id
                if var entry = activeRunsByConversationID[conversationID], entry.runID == runID {
                    entry.daemonSessionID = daemonSessionID
                    if var ctx = entry.remoteContext, ctx.sessionID != daemonSessionID {
                        let currentSessionGen = ctx.sessionGeneration
                        ctx.sessionID = daemonSessionID
                        ctx.sessionGeneration += 1
                        entry.remoteContext = ctx
                        activeRunsByConversationID[conversationID] = entry
                        await sendActiveRemoteFrame(
                            conversationID: conversationID,
                            runID: runID,
                            type: "bot_session_update",
                            extra: [
                                "session_id": daemonSessionID,
                                "session_generation": currentSessionGen,
                            ]
                        )
                    } else {
                        activeRunsByConversationID[conversationID] = entry
                    }
                }
            } else {
                daemonSessionID = conversationID
                if var entry = activeRunsByConversationID[conversationID], entry.runID == runID {
                    entry.daemonSessionID = daemonSessionID
                    activeRunsByConversationID[conversationID] = entry
                }
            }

            try Task.checkCancellation()
            var completedTurn: AdeckDaemonClient.DaemonTurnResult?

            do {
                for try await event in client.streamSessionTurn(
                    sessionID: daemonSessionID,
                    prompt: userMessage,
                    coordinatorCLI: driverID,
                    model: modelID,
                    reasoningEffort: reasoningEffort,
                    permissionMode: permissionMode,
                    workspacePath: workspacePath,
                    agentID: resolvedAgentID,
                    clientOperationID: operationID,
                    detachOnDisconnect: true
                ) {
                    try Task.checkCancellation()
                    switch event {
                    case .started:
                        await MainActor.run {
                            AdeckDaemonStore.shared.streamingBuffer.setStatus(
                                String(localized: "Thinking…"),
                                conversationID: conversationID,
                                runID: runID
                            )
                        }
                    case .delta(let delta):
                        accumulated += delta
                        syncState.setSnapshot(
                            ActiveRunSyncSnapshot(
                                conversationID: conversationID,
                                runID: runID,
                                isLocal: !isRemote,
                                userMessageText: userMessage,
                                partialTranscript: accumulated,
                                planSubmitted: false
                            ),
                            for: conversationID
                        )
                        if isRemote {
                            await maybeSendRemoteOutput(
                                conversationID: conversationID,
                                runID: runID,
                                content: accumulated,
                                force: false
                            )
                        }
                        await MainActor.run {
                            AdeckDaemonStore.shared.streamingBuffer.appendDelta(
                                delta,
                                conversationID: conversationID,
                                runID: runID
                            )
                            RemoteAccessController.shared.publishBotDeviceEvent(
                                conversationID: conversationID,
                                runID: runID,
                                content: accumulated,
                                status: "streaming"
                            )
                        }
                    case .status(let status):
                        await MainActor.run {
                            AdeckDaemonStore.shared.streamingBuffer.setStatus(
                                status,
                                conversationID: conversationID,
                                runID: runID
                            )
                        }
                    case .activity(let act):
                        let mapped = AdeckDaemonToolActivity(
                            id: act.id,
                            name: act.name,
                            input: act.input,
                            output: act.output,
                            status: act.status
                        )
                        await MainActor.run {
                            AdeckDaemonStore.shared.streamingBuffer.upsertActivity(
                                mapped,
                                conversationID: conversationID,
                                runID: runID
                            )
                        }
                    case .usage(let rawUsage):
                        let mapped = AdeckDaemonTokenUsage(
                            inputTokens: rawUsage.inputTokens,
                            outputTokens: rawUsage.outputTokens,
                            cachedInputTokens: rawUsage.cachedInputTokens,
                            cacheWriteTokens: rawUsage.cacheWriteTokens,
                            lastTurnInputTokens: rawUsage.lastTurnInputTokens,
                            lastTurnCachedInputTokens: rawUsage.lastTurnCachedInputTokens,
                            contextWindow: rawUsage.contextWindow,
                            model: rawUsage.model,
                            reportsCache: rawUsage.reportsCache
                        )
                        await MainActor.run {
                            AdeckDaemonStore.shared.streamingBuffer.setUsage(
                                mapped,
                                conversationID: conversationID,
                                runID: runID
                            )
                        }
                    case .reset:
                        accumulated = ""
                        syncState.setSnapshot(
                            ActiveRunSyncSnapshot(
                                conversationID: conversationID,
                                runID: runID,
                                isLocal: !isRemote,
                                userMessageText: userMessage,
                                partialTranscript: "",
                                planSubmitted: false
                            ),
                            for: conversationID
                        )
                        await MainActor.run {
                            AdeckDaemonStore.shared.streamingBuffer.reset(
                                conversationID: conversationID,
                                runID: runID
                            )
                        }
                    case .completed(let turn):
                        completedTurn = turn
                    case .error(let message):
                        throw NSError(
                            domain: "AdeckDaemon",
                            code: 500,
                            userInfo: [NSLocalizedDescriptionKey: message]
                        )
                    }
                }
            } catch let httpError as AdeckDaemonClient.SSEHTTPError where httpError.statusCode == 404 {
                // Graceful fallback for an older running daemon binary that predates `/turns/stream`.
                completedTurn = try await client.runSessionTurn(
                    sessionID: daemonSessionID,
                    prompt: userMessage,
                    coordinatorCLI: driverID,
                    model: modelID,
                    reasoningEffort: reasoningEffort,
                    permissionMode: permissionMode,
                    workspacePath: workspacePath,
                    agentID: resolvedAgentID,
                    clientOperationID: operationID
                )
            }

            try Task.checkCancellation()

            let finalReply = (completedTurn?.reply ?? accumulated)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !finalReply.isEmpty {
                await MainActor.run {
                    AdeckDaemonStore.shared.streamingBuffer.finalizeOutput(
                        finalReply,
                        conversationID: conversationID,
                        runID: runID
                    )
                }
            } else {
                await MainActor.run {
                    AdeckDaemonStore.shared.streamingBuffer.clear(
                        conversationID: conversationID,
                        runID: runID
                    )
                }
            }
            let exitCode = completedTurn?.exitCode ?? 0
            let errorMessage: String? = exitCode == 0
                ? nil
                : "AdeckDaemon turn exited with code \(exitCode)"
            if isRemote {
                if exitCode != 0 {
                    var extra: [String: Any] = ["error_code": "adeck_daemon_process_failed"]
                    if !finalReply.isEmpty {
                        extra["content"] = Self.clampedRemoteOutput(finalReply)
                    }
                    await sendActiveRemoteFrame(
                        conversationID: conversationID,
                        runID: runID,
                        type: "bot_run_failed",
                        extra: extra,
                        isTerminal: true
                    )
                } else if finalReply.isEmpty {
                    await sendActiveRemoteFrame(
                        conversationID: conversationID,
                        runID: runID,
                        type: "bot_run_failed",
                        extra: ["error_code": "adeck_daemon_empty_response"],
                        isTerminal: true
                    )
                } else {
                    await sendActiveRemoteFrame(
                        conversationID: conversationID,
                        runID: runID,
                        type: "bot_run_finished",
                        extra: ["content": Self.clampedRemoteOutput(finalReply)],
                        isTerminal: true
                    )
                }
            }
            await finishTurn(
                conversationID: conversationID,
                runID: runID,
                errorMessage: errorMessage
            )
        } catch is CancellationError {
            if isRemote {
                var extra: [String: Any] = [:]
                let partial = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
                if !partial.isEmpty {
                    extra["content"] = Self.clampedRemoteOutput(partial)
                }
                await sendActiveRemoteFrame(
                    conversationID: conversationID,
                    runID: runID,
                    type: "bot_run_canceled",
                    extra: extra,
                    isTerminal: true
                )
            }
            await MainActor.run {
                AdeckDaemonStore.shared.streamingBuffer.clear(
                    conversationID: conversationID,
                    runID: runID
                )
            }
            let daemonSID = activeRunsByConversationID[conversationID]?.daemonSessionID ?? conversationID
            await cancelActiveRustDispatches(sessionID: daemonSID)
            await finishTurn(conversationID: conversationID, runID: runID, errorMessage: nil, canceled: true)
        } catch {
            Self.logger.error("Rust AdeckDaemon turn failed: \(error.localizedDescription, privacy: .public)")
            if isRemote {
                var extra: [String: Any] = ["error_code": "adeck_daemon_host_failed"]
                let partial = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
                if !partial.isEmpty {
                    extra["content"] = Self.clampedRemoteOutput(partial)
                }
                await sendActiveRemoteFrame(
                    conversationID: conversationID,
                    runID: runID,
                    type: "bot_run_failed",
                    extra: extra,
                    isTerminal: true
                )
            }
            await MainActor.run {
                AdeckDaemonStore.shared.streamingBuffer.clear(
                    conversationID: conversationID,
                    runID: runID
                )
            }
            await finishTurn(
                conversationID: conversationID,
                runID: runID,
                errorMessage: error.localizedDescription
            )
        }
    }

    private func maybeSendRemoteOutput(
        conversationID: String,
        runID: String,
        content: String,
        force: Bool
    ) async {
        guard var entry = activeRunsByConversationID[conversationID],
              var ctx = entry.remoteContext,
              ctx.runID == runID,
              !ctx.terminalFrameSent else { return }
        let clamped = Self.clampedRemoteOutput(content)
        guard clamped != ctx.lastSentContent else { return }
        let now = Date()
        let elapsed = now.timeIntervalSince(ctx.lastOutputSentAt)
        guard force || ctx.lastSentContent.isEmpty || elapsed >= Self.remoteOutputMinInterval else {
            return
        }
        ctx.lastSentContent = clamped
        ctx.lastOutputSentAt = now
        entry.remoteContext = ctx
        activeRunsByConversationID[conversationID] = entry
        await sendActiveRemoteFrame(
            conversationID: conversationID,
            runID: runID,
            type: "bot_output",
            extra: ["content": clamped]
        )
    }

    private func sendActiveRemoteFrame(
        conversationID: String,
        runID: String,
        type: String,
        extra: [String: Any] = [:],
        isTerminal: Bool = false
    ) async {
        guard var entry = activeRunsByConversationID[conversationID],
              var ctx = entry.remoteContext,
              ctx.runID == runID,
              !ctx.terminalFrameSent else { return }
        let sequence = ctx.nextHostSequence
        ctx.nextHostSequence += 1
        if isTerminal {
            ctx.terminalFrameSent = true
        }
        entry.remoteContext = ctx
        activeRunsByConversationID[conversationID] = entry
        var frame: [String: Any] = [
            "type": type,
            "conversation_id": ctx.conversationID,
            "run_id": ctx.runID,
            "dispatch_generation": ctx.dispatchGeneration,
            "lease": ctx.lease,
            "host_sequence": sequence,
        ]
        for (key, value) in extra {
            frame[key] = value
        }
        await MainActor.run {
            RemoteAccessController.shared.sendAdeckDaemonFrame(frame)
        }
    }

    private func sendOneShotRemoteFrame(
        dispatch: AdeckDaemonDispatch,
        type: String,
        extra: [String: Any] = [:]
    ) async {
        var frame: [String: Any] = [
            "type": type,
            "conversation_id": dispatch.conversationID,
            "run_id": dispatch.runID,
            "dispatch_generation": dispatch.dispatchGeneration,
            "lease": dispatch.lease,
            "host_sequence": dispatch.nextHostSequence,
        ]
        for (key, value) in extra {
            frame[key] = value
        }
        await MainActor.run {
            RemoteAccessController.shared.sendAdeckDaemonFrame(frame)
        }
    }

    private static func clampedRemoteOutput(_ text: String) -> String {
        if text.count <= maxRemoteOutputLength {
            return text
        }
        return String(text.prefix(maxRemoteOutputLength))
    }

    private func finishTurn(
        conversationID: String,
        runID: String,
        errorMessage: String?,
        canceled: Bool = false
    ) async {
        if activeRunsByConversationID[conversationID]?.runID == runID {
            activeRunsByConversationID.removeValue(forKey: conversationID)
            syncState.setSnapshot(nil, for: conversationID)
        }
        await MainActor.run {
            RemoteAccessController.shared.notifyMobileAdeckDaemonRunEnded(runID: runID)
            AdeckDaemonBackend.shared.clearActiveRun(conversationID: conversationID)
            if let errorMessage, !errorMessage.isEmpty {
                AdeckDaemonStore.shared.reportRuntimeError(errorMessage)
            }
            AdeckDaemonStore.shared.runtimeDidFinish(
                conversationID: conversationID,
                runID: runID,
                canceled: canceled,
                failed: errorMessage != nil
            )
            RemoteAccessController.shared.publishBotDeviceEvent(
                conversationID: conversationID,
                runID: runID,
                content: nil,
                status: canceled ? "canceled" : (errorMessage != nil ? "failed" : "final")
            )
        }
    }

    private func cancelActiveRustDispatches(sessionID: String) async {
        let client = AdeckDaemonClient.shared
        if let dispatches = try? await client.listDispatches(sessionID: sessionID, activeOnly: true) {
            for item in dispatches {
                try? await client.stopDispatch(id: item.id)
            }
        }
    }
}

#endif
