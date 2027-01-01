import AdeckCore
import Foundation

extension AppState {
    static func osc7501SessionKey(forSurfaceId surfaceId: String) -> String {
        "osc7501:\(surfaceId)"
    }

    /// Ingest an OSC 7501 Program Status report for a terminal surface.
    ///
    /// Deduplication rule:
    /// - When a live Hook-backed session already owns `surfaceId`, we never create
    ///   a duplicate card; we only merge `progress` / `programStatusMessage` /
    ///   `programStatusError` onto that hook session.
    /// - Otherwise, we synthesize/update `"osc7501:<surfaceId>"` so zero-install
    ///   remote SSH agents (Claude Code >=2.1.295, Codex >=0.166.0, etc.) appear
    ///   identically across tabs, menu-bar status, and notifications.
    func handleProgramStatus(
        surfaceId: String,
        report: ProgramStatusReport,
        remoteHostId: String?,
        remoteHostName: String?,
        workingDirectory: String?,
        foregroundPid: Int32? = nil,
        foregroundExecutablePath: String? = nil,
        now: Date = Date()
    ) {
        guard !surfaceId.isEmpty else { return }

        let syntheticId = Self.osc7501SessionKey(forSurfaceId: surfaceId)
        let isRemote = (remoteHostId?.isEmpty == false) || (remoteHostName?.isEmpty == false)

        // Do not activate any Agent monitoring (including zero-install OSC 7501
        // status) while global Agent Hooks are disabled.
        guard isLocalMonitoringAllowed() else {
            programStatusStates.removeValue(forKey: surfaceId)
            if sessions[syntheticId] != nil {
                removeSession(syntheticId)
                refreshDerivedState()
            }
            return
        }

        // Do not activate any remote Agent monitoring (including zero-install
        // OSC 7501 status) unless the remote bridge has been injected on this host.
        if isRemote {
            guard isRemoteMonitoringAllowed(hostId: remoteHostId, hostName: remoteHostName) else {
                programStatusStates.removeValue(forKey: surfaceId)
                if sessions[syntheticId] != nil {
                    removeSession(syntheticId)
                    refreshDerivedState()
                }
                return
            }
        } else if let exePath = foregroundExecutablePath,
                  CLIProcessResolver.isInteractiveShell(exePath) {
            // A local interactive shell owns the PTY foreground: any trailing
            // OSC 7501 frame belongs to an already-exited CLI and must not
            // create or keep alive a synthetic agent card.
            programStatusStates.removeValue(forKey: surfaceId)
            if sessions[syntheticId] != nil {
                removeSession(syntheticId)
                refreshDerivedState()
            }
            return
        }

        var state = programStatusStates[surfaceId] ?? ProgramStatusSurfaceState()
        let transitionedToDone = state.apply(report, now: now)
        if state.isEmpty {
            programStatusStates.removeValue(forKey: surfaceId)
        } else {
            programStatusStates[surfaceId] = state
        }

        // Check whether a live hook-backed session already owns this surface.
        if let hookEntry = sessions.first(where: { key, session in
            key != syntheticId
                && session.telemetryOrigin == .hook
                && session.adeckSurfaceId == surfaceId
        }) {
            if let agg = state.aggregate() {
                sessions[hookEntry.key]?.programStatusProgress = agg.progress
                sessions[hookEntry.key]?.programStatusMessage = agg.message
                sessions[hookEntry.key]?.programStatusError = agg.isError
            } else {
                sessions[hookEntry.key]?.programStatusProgress = nil
                sessions[hookEntry.key]?.programStatusMessage = nil
                sessions[hookEntry.key]?.programStatusError = false
            }
            if sessions[syntheticId] != nil {
                removeSession(syntheticId)
                refreshDerivedState()
            }
            return
        }

        guard let agg = state.aggregate() else {
            if sessions[syntheticId] != nil {
                removeSession(syntheticId)
                refreshDerivedState()
            }
            return
        }

        let resolvedSource: String = {
            if !isRemote,
               let exePath = foregroundExecutablePath,
               let inferred = CLIProcessResolver.inferSource(
                   ancestry: [(pid: foregroundPid ?? 1, executablePath: exePath)]
               ) {
                return inferred
            }
            return agg.source
        }()

        var snapshot = sessions[syntheticId] ?? SessionSnapshot(startTime: now)
        let previousStatus = snapshot.status
        snapshot.telemetryOrigin = .osc7501
        snapshot.adeckSurfaceId = surfaceId
        snapshot.source = resolvedSource
        snapshot.status = agg.agentStatus
        snapshot.lastActivity = agg.updatedAt
        snapshot.programStatusProgress = agg.progress
        snapshot.programStatusMessage = agg.message
        snapshot.programStatusError = agg.isError
        if let cwd = workingDirectory, !cwd.isEmpty {
            snapshot.cwd = cwd
        }
        if let remoteHostId, !remoteHostId.isEmpty {
            snapshot.remoteHostId = remoteHostId
            snapshot.remoteHostName = (remoteHostName?.isEmpty == false) ? remoteHostName : remoteHostId
        }
        if let title = agg.title, !title.isEmpty {
            snapshot.sessionTitle = title
        }
        if let message = agg.message, !message.isEmpty {
            snapshot.toolDescription = message
            if agg.rawState == .done || agg.rawState == .idle {
                snapshot.lastAssistantMessage = message
            }
        }
        if !isRemote, let pid = foregroundPid, pid > 0,
           let process = Self.liveProcessIdentity(for: pid) {
            snapshot.cliPid = process.pid
            snapshot.cliStartTime = process.startTime
        }
        if agg.agentStatus == .running || agg.agentStatus == .processing {
            snapshot.interrupted = false
            snapshot.turnEndedAt = nil
            if snapshot.turnStartedAt == nil {
                snapshot.turnStartedAt = now
            }
        } else if transitionedToDone {
            snapshot.interrupted = false
            snapshot.turnStartedAt = nil
            snapshot.turnEndedAt = now
        } else if agg.agentStatus == .idle {
            snapshot.turnStartedAt = nil
            if agg.isError {
                snapshot.interrupted = true
            }
        }

        sessions[syntheticId] = snapshot
        if !isRemote, snapshot.cliPid != nil {
            tryMonitorSession(syntheticId)
        }
        activeSessionId = syntheticId

        if transitionedToDone {
            enqueueCompletion(syntheticId)
            SoundManager.shared.handleEvent("Stop")
        } else if previousStatus != .waitingApproval && previousStatus != .waitingQuestion,
                  agg.agentStatus == .waitingApproval || agg.agentStatus == .waitingQuestion {
            SoundManager.shared.handleEvent("Notification")
        }

        refreshDerivedState()
    }

    /// Called when OSC 133;A (`prompt_start`) fires on a surface.
    /// Returning to a shell prompt means the foreground CLI that emitted OSC
    /// 7501 has exited, so clear any surface program-status records and remove
    /// any synthetic OSC 7501 agent card right away instead of leaving a ghost
    /// idle card behind until the staleness sweep.
    func handlePromptStart(surfaceId: String, now: Date = Date()) {
        guard !surfaceId.isEmpty else { return }
        let syntheticId = Self.osc7501SessionKey(forSurfaceId: surfaceId)
        let hadProgramState = programStatusStates.removeValue(forKey: surfaceId) != nil
        var didMutate = false

        for (key, session) in sessions where key != syntheticId && session.adeckSurfaceId == surfaceId {
            if session.programStatusProgress != nil
                || session.programStatusMessage != nil
                || session.programStatusError {
                sessions[key]?.programStatusProgress = nil
                sessions[key]?.programStatusMessage = nil
                sessions[key]?.programStatusError = false
                didMutate = true
            }
        }

        if sessions[syntheticId] != nil {
            removeSession(syntheticId)
            didMutate = true
        }

        if didMutate || hadProgramState {
            refreshDerivedState()
        }
    }

    /// Called when a surface's SSH connection transitions back to `.local` (SSH exited).
    /// Drops any remote-tagged sessions bound to that surface immediately.
    func handleRemoteSSHExited(surfaceId: String) {
        guard !surfaceId.isEmpty else { return }
        programStatusStates.removeValue(forKey: surfaceId)
        let ids = sessions.compactMap { key, session in
            (session.adeckSurfaceId == surfaceId && session.isRemote) ? key : nil
        }
        guard !ids.isEmpty else { return }
        for id in ids {
            removeSession(id)
        }
        refreshDerivedState()
    }
}
