import AppKit
import AdeckHUD
import AdeckCore

/// Execution target for resuming or forking an Agent session.
enum AgentSessionLaunchTarget: String, Equatable, Sendable {
    case currentTerminal
    case newTerminal
    case visual
}

/// Resolves the agent session bound to a terminal tab/window and opens resume
/// or fork commands in the current terminal, a new terminal tab, or Visual Agent Mode.
@MainActor
enum AgentSessionActions {
    struct Binding {
        let sessionID: String
        let agentID: String
        let cwd: String?
        let surface: Ghostty.SurfaceView

        var forkCommand: String? {
            AgentResumeCommand.forkCommand(agentID: agentID, sessionID: sessionID)
        }
    }

    /// Pure idle-terminal predicate so callers and tests share one exact rule:
    /// a surface is eligible for in-place execution only when its process is alive,
    /// no Visual Agent presentation is covering it, no live Agent owns it, and it
    /// sits at an empty shell prompt (or a plain interactive shell with no partial input).
    static func isTerminalSurfaceIdle(
        processExited: Bool,
        isShowingVisualAgent: Bool,
        isAtEmptyPrompt: Bool,
        isWaitingForInput: Bool,
        foregroundExecutablePath: String?,
        hasLiveAgentSession: Bool
    ) -> Bool {
        guard !processExited, !isShowingVisualAgent, !hasLiveAgentSession else {
            return false
        }
        if isAtEmptyPrompt {
            return true
        }
        guard let path = foregroundExecutablePath else {
            return false
        }
        guard CLIProcessResolver.isInteractiveShell(path) else {
            return false
        }
        // When shell integration reports prompt input state (`isWaitingForInput`)
        // without `isAtEmptyPrompt`, the user has already typed partial text.
        return !isWaitingForInput
    }

    /// Returns the focused idle terminal surface of `controller` if it can safely
    /// accept an injected resume or fork command right now.
    static func idleSurface(in controller: BaseTerminalController?) -> Ghostty.SurfaceView? {
        guard let controller,
              controller.visualAgentPresentation == nil,
              controller.pendingVisualAgentLaunch?.isExpired != false,
              let surface = controller.focusedSurface ?? controller.surfaceTree.first,
              let model = surface.surfaceModel else {
            return nil
        }
        let surfaceID = surface.id.uuidString
        let hasLiveHook: Bool = {
            guard let match = AdeckHUDManager.shared.session(forSurfaceId: surfaceID) else {
                return false
            }
            return isLiveForegroundSession(surface: surface, session: match.session)
        }()
        let isIdle = isTerminalSurfaceIdle(
            processExited: surface.processExited,
            isShowingVisualAgent: controller.visualAgentPresentation != nil
                || controller.isPaneShowingVisualAgent(surface.id),
            isAtEmptyPrompt: model.isAtEmptyPrompt,
            isWaitingForInput: model.isWaitingForInput,
            foregroundExecutablePath: model.foregroundExecutablePath,
            hasLiveAgentSession: hasLiveHook
        )
        return isIdle ? surface : nil
    }

    /// Returns the idle terminal surface hosted in `anchorWindow`, if `anchorWindow`
    /// is a terminal window whose active pane is idle.
    static func idleSurface(in anchorWindow: NSWindow?) -> Ghostty.SurfaceView? {
        guard let controller = anchorWindow?.windowController as? BaseTerminalController else {
            return nil
        }
        return idleSurface(in: controller)
    }

    /// Pure helper that prepares the shell command line to run inside an idle local
    /// terminal, automatically prepending `cd -- <dir> &&` when the target session's
    /// local directory differs from the terminal's current working directory, or
    /// wrapping remote sessions in `ssh -t ...`.
    static func currentTerminalCommand(
        _ command: String,
        workingDirectory: String?,
        currentDirectory: String?,
        remoteEndpoint: RemoteWorkspaceEndpoint?,
        directoryExists: (String) -> Bool = { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
    ) -> String {
        if let remoteEndpoint {
            return remoteSSHCommand(command, endpoint: remoteEndpoint, remoteDirectory: workingDirectory)
        }
        guard let targetDir = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
              !targetDir.isEmpty,
              directoryExists(targetDir) else {
            return command
        }
        let normalizedTarget = CwdMatch.normalize(targetDir)
        let normalizedCurrent = currentDirectory.map { CwdMatch.normalize($0) }
        if normalizedCurrent == normalizedTarget {
            return command
        }
        return "cd -- \(Ghostty.Shell.quote(targetDir)) && \(command)"
    }

    /// The hook-tracked agent session on this controller, preferring the
    /// focused pane and then any other split in the tab.
    static func binding(for controller: BaseTerminalController?) -> Binding? {
        guard let controller else { return nil }

        var surfaces: [Ghostty.SurfaceView] = []
        if let focused = controller.focusedSurface {
            surfaces.append(focused)
        }
        for surface in controller.surfaceTree where surface !== controller.focusedSurface {
            surfaces.append(surface)
        }

        for surface in surfaces {
            guard let match = AdeckHUDManager.shared.session(forSurfaceId: surface.id.uuidString)
            else { continue }
            let source = AgentSessionRecord.source(forSessionSource: match.session.source)
            guard let sessionID = match.session.realProviderSessionId(sessionId: match.sessionId) else {
                continue
            }
            return Binding(
                sessionID: sessionID,
                agentID: source.id,
                cwd: match.session.cwd ?? surface.pwd,
                surface: surface)
        }
        return nil
    }

    /// Only a materialized, idle shell with saved agent metadata can resume in place.
    static func resumeLastSessionCommand(for surface: Ghostty.SurfaceView) -> String? {
        if surface.restoredAgentSession == nil,
           let saved = AdeckHUDManager.shared.restoredSession(forSurfaceId: surface.id.uuidString) {
            surface.restoreAgentSessionIfNeeded(from: saved)
        }
        return surface.restoredAgentSession?.commandIfIdle(
            processExited: surface.processExited,
            isWaitingForInput: surface.surfaceModel?.isAtEmptyPrompt == true)
    }

    static func resumeLastSessionMenuItem(for controller: TerminalController?) -> NSMenuItem? {
        guard let controller,
              let surface = controller.focusedSurface ?? controller.surfaceTree.first,
              resumeLastSessionCommand(for: surface) != nil else { return nil }
        let item = NSMenuItem(
            title: String(localized: "Resume Last Session"),
            action: #selector(TerminalController.resumeLastAgentSession(_:)),
            keyEquivalent: "")
        item.target = controller
        item.representedObject = surface
        item.setImageIfDesired(systemSymbolName: "arrow.counterclockwise")

        let submenu = NSMenu(title: String(localized: "Resume Last Session"))
        let currentItem = NSMenuItem(
            title: String(localized: "Resume in Current Terminal"),
            action: #selector(TerminalController.resumeLastAgentSession(_:)),
            keyEquivalent: "")
        currentItem.target = controller
        currentItem.representedObject = surface
        currentItem.setImageIfDesired(systemSymbolName: "terminal")
        submenu.addItem(currentItem)

        let newTabItem = NSMenuItem(
            title: String(localized: "Resume in New Terminal"),
            action: #selector(TerminalController.resumeLastAgentSessionInNewTerminal(_:)),
            keyEquivalent: "")
        newTabItem.target = controller
        newTabItem.representedObject = surface
        newTabItem.setImageIfDesired(systemSymbolName: "plus.square.on.square")
        submenu.addItem(newTabItem)

        let visualItem = NSMenuItem(
            title: String(localized: "Visual Resume"),
            action: #selector(TerminalController.resumeLastAgentSessionVisually(_:)),
            keyEquivalent: "")
        visualItem.target = controller
        visualItem.representedObject = surface
        visualItem.setImageIfDesired(systemSymbolName: "sparkles")
        submenu.addItem(visualItem)

        item.submenu = submenu
        return item
    }

    static func forkSessionMenuItem(for controller: TerminalController?) -> NSMenuItem? {
        guard let controller,
              let binding = binding(for: controller),
              binding.forkCommand != nil else { return nil }
        let item = NSMenuItem(
            title: String(localized: "Fork Session"),
            action: nil,
            keyEquivalent: "")
        item.setImageIfDesired(systemSymbolName: "arrow.triangle.branch")

        let submenu = NSMenu(title: String(localized: "Fork Session"))
        let newTabItem = NSMenuItem(
            title: String(localized: "Fork in New Terminal"),
            action: #selector(TerminalController.forkAgentSession(_:)),
            keyEquivalent: "")
        newTabItem.target = controller
        newTabItem.setImageIfDesired(systemSymbolName: "terminal")
        submenu.addItem(newTabItem)

        let visualItem = NSMenuItem(
            title: String(localized: "Visual Fork"),
            action: #selector(TerminalController.forkAgentSessionVisually(_:)),
            keyEquivalent: "")
        visualItem.target = controller
        visualItem.setImageIfDesired(systemSymbolName: "sparkles")
        submenu.addItem(visualItem)

        item.submenu = submenu
        return item
    }

    static func resumeLastSession(
        in surface: Ghostty.SurfaceView,
        target: AgentSessionLaunchTarget = .currentTerminal
    ) {
        // Recheck the exact clicked pane: it may have become busy while the menu was open.
        guard let command = resumeLastSessionCommand(for: surface),
              let restored = surface.restoredAgentSession else { return }
        let profile = AgentSessionLaunchProfile(
            permissionMode: restored.permissionMode,
            launchArguments: restored.launchArguments,
            executableOverride: restored.executableOverride
        )
        AgentSessionLaunchProfileStore.shared.save(
            agentID: restored.agentID,
            sessionID: restored.sessionID,
            permissionMode: profile.permissionMode,
            launchArguments: profile.launchArguments,
            executableOverride: profile.executableOverride,
            mergeWithExisting: true
        )
        switch target {
        case .currentTerminal:
            guard let model = surface.surfaceModel else { return }
            surface.disarmRestoredResumeQuickRecall()
            surface.presentAndFocus()
            model.sendText(command)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) { [weak surface] in
                guard let surface, !surface.processExited else { return }
                surface.surfaceModel?.sendKeyEvent(.init(key: .enter))
            }
        case .newTerminal:
            openCommandInNewTab(
                command,
                workingDirectory: surface.effectivePwd,
                from: surface,
                autoExecute: true
            )
        case .visual:
            let source = AgentSessionRecord.source(forSessionSource: restored.agentID)
            let record = AgentSessionScanner.cachedSession(
                source: source,
                sessionID: restored.sessionID
            ) ?? AgentSessionRecord(
                id: restored.sessionID,
                source: source,
                title: "",
                transcriptPath: "",
                lastModified: Date(),
                isRunning: false
            )
            VisualAgentSessionLauncher.resumeInNewVisualTab(
                record: record,
                workingDirectory: surface.effectivePwd,
                command: command,
                profile: profile.isEmpty ? nil : profile,
                anchorWindow: surface.window
            )
        }
    }

    /// Finds the live local terminal surface and hook snapshot currently running
    /// this provider session. Transcript identity alone is insufficient: the hook
    /// PID must still own the surface's foreground process group.
    ///
    /// Falls back to verifying the surface's live foreground process group when
    /// a restored/resumed or freshly launched empty Agent CLI has not fired its
    /// first post-launch hook yet, so the visual composer works immediately.
    static func liveSessionMatch(
        agentID: String,
        sessionID: String,
        liveSurfaceID: String? = nil
    ) -> (surface: Ghostty.SurfaceView, snapshot: SessionSnapshot)? {
        let expectedSource = AgentSessionRecord.source(forSessionSource: agentID)
        let expectedCanonical = AgentResumeCommand.canonicalAgentID(expectedSource.id)
        let isPendingID = sessionID.hasPrefix(AgentSessionRecord.livePendingIDPrefix)
            || sessionID.hasPrefix(AgentSessionRecord.osc7501IDPrefix)
        let targetSurfaceID: String? = {
            if let liveSurfaceID, !liveSurfaceID.isEmpty { return liveSurfaceID }
            if sessionID.hasPrefix(AgentSessionRecord.livePendingIDPrefix) {
                let suffix = String(sessionID.dropFirst(AgentSessionRecord.livePendingIDPrefix.count))
                return suffix.isEmpty ? nil : suffix
            }
            if sessionID.hasPrefix(AgentSessionRecord.osc7501IDPrefix) {
                let suffix = String(sessionID.dropFirst(AgentSessionRecord.osc7501IDPrefix.count))
                return suffix.isEmpty ? nil : suffix
            }
            return nil
        }()

        var surfaces: [Ghostty.SurfaceView] = []
        var seenControllers = Set<ObjectIdentifier>()
        for window in NSApp.windows {
            guard let controller = window.windowController as? BaseTerminalController else { continue }
            guard seenControllers.insert(ObjectIdentifier(controller)).inserted else { continue }
            for surface in controller.surfaceTree where !surface.processExited {
                surfaces.append(surface)
            }
        }

        // Pass 1: exact live hook match (canonical path).
        if !isPendingID {
            for surface in surfaces {
                guard let match = AdeckHUDManager.shared.session(
                          forSurfaceId: surface.id.uuidString
                      ),
                      AgentSessionRecord.source(forSessionSource: match.session.source) == expectedSource,
                      match.session.displaySessionId(sessionId: match.sessionId) == sessionID,
                      surface.surfaceModel != nil else { continue }

                if isLiveForegroundSession(surface: surface, session: match.session) {
                    return (surface, match.session)
                }
            }
        }

        // Pass 2: live foreground CLI process before its first hook arrives
        // (directly-launched empty Agent pane or restored/resumed Agent).
        for surface in surfaces {
            guard let model = surface.surfaceModel else { continue }
            let surfaceUUID = surface.id.uuidString

            // If a specific live surface was requested, only match that pane.
            if let targetSurfaceID, surfaceUUID != targetSurfaceID {
                continue
            }

            let fgResolution = CLIProcessResolver.currentAgentResolution(
                activeHookSource: nil,
                activeHookPID: nil,
                foregroundPID: model.foregroundPID,
                foregroundExecutablePath: model.foregroundExecutablePath
            )
            guard let fgSource = fgResolution?.source,
                  AgentSessionRecord.source(forSessionSource: fgSource) == expectedSource else {
                continue
            }

            // If this surface ALREADY has a live foreground hook for this exact
            // provider (for example right after a pending empty pane sends its
            // first message), surface that live hook snapshot directly.
            if let hookMatch = AdeckHUDManager.shared.session(forSurfaceId: surfaceUUID),
               AgentSessionRecord.source(forSessionSource: hookMatch.session.source) == expectedSource,
               isLiveForegroundSession(surface: surface, session: hookMatch.session) {
                let hookDisplayID = hookMatch.session.displaySessionId(sessionId: hookMatch.sessionId)
                if isPendingID || hookDisplayID == sessionID {
                    return (surface, hookMatch.session)
                }
                // A different real session now owns this pane.
                continue
            }

            let foregroundProcesses: [Ghostty.Surface.ProcessIdentity] = {
                guard let fgPID = model.foregroundPID, fgPID > 0 else { return [] }
                return Ghostty.Surface.processIdentitiesByGroup([fgPID])[fgPID] ?? []
            }()
            let extracted = AgentLaunchFlagsExtractor.extract(from: foregroundProcesses)

            if targetSurfaceID == nil {
                // Opened from History without a bound surface: require explicit
                // resumed session identity from argv or Adeck's restore metadata.
                let argvMatches = extracted.map {
                    AgentResumeCommand.canonicalAgentID($0.agentID) == expectedCanonical
                        && $0.sessionIDFromArgv == sessionID
                } ?? false
                let restoredMatches: Bool = {
                    if let restored = surface.restoredAgentSession,
                       AgentResumeCommand.canonicalAgentID(restored.agentID) == expectedCanonical,
                       restored.sessionID == sessionID {
                        return true
                    }
                    if let saved = AdeckHUDManager.shared.restoredSession(forSurfaceId: surfaceUUID),
                       AgentResumeCommand.canonicalAgentID(
                           AgentSessionRecord.source(forSessionSource: saved.source).id
                       ) == expectedCanonical,
                       saved.sessionId == sessionID {
                        return true
                    }
                    return false
                }()
                guard argvMatches || restoredMatches else { continue }
            }

            var synthesized = SessionSnapshot(startTime: Date())
            synthesized.status = .idle
            synthesized.source = expectedSource.id
            synthesized.cwd = surface.effectivePwd
            if let fgPID = model.foregroundPID, fgPID > 0 {
                synthesized.cliPid = Int32(fgPID)
            }
            synthesized.permissionMode = extracted?.permissionMode
            return (surface, synthesized)
        }

        // Pass 3: freshly launched Visual Agent tab whose shell is still starting the CLI
        // binary before foregroundExecutablePath transitions from the shell to the Agent.
        if let targetSurfaceID {
            for surface in surfaces where surface.id.uuidString == targetSurfaceID {
                guard let controller = surface.window?.windowController as? BaseTerminalController,
                      let pending = controller.pendingVisualAgentLaunch,
                      !pending.isExpired,
                      pending.surfaceID == targetSurfaceID,
                      AgentSessionRecord.source(forSessionSource: pending.sourceID) == expectedSource else {
                    continue
                }
                var synthesized = SessionSnapshot(startTime: pending.startedAt)
                synthesized.status = .idle
                synthesized.source = expectedSource.id
                synthesized.cwd = surface.effectivePwd ?? pending.workingDirectory
                synthesized.permissionMode = pending.initialPermissionMode
                return (surface, synthesized)
            }
        }
        return nil
    }

    /// Returns the live hook-tracked record currently running on `surfaceID`
    /// once the Agent CLI creates a real provider session ID / transcript.
    static func liveHookRecord(
        forSurfaceID surfaceID: String,
        expectedSource: AgentSource
    ) -> AgentSessionRecord? {
        var seenControllers = Set<ObjectIdentifier>()
        for window in NSApp.windows {
            guard let controller = window.windowController as? BaseTerminalController else { continue }
            guard seenControllers.insert(ObjectIdentifier(controller)).inserted else { continue }
            for surface in controller.surfaceTree where !surface.processExited && surface.id.uuidString == surfaceID {
                guard let match = AdeckHUDManager.shared.session(forSurfaceId: surfaceID),
                      AgentSessionRecord.source(forSessionSource: match.session.source) == expectedSource,
                      isLiveForegroundSession(surface: surface, session: match.session) else {
                    return nil
                }
                return AgentSessionRecord(
                    hookSession: match.session,
                    sessionId: match.sessionId,
                    liveSurfaceID: surfaceID
                )
            }
        }
        return nil
    }

    /// Canonical foreground liveness check shared across target pickers and live
    /// message delivery so ended CLI sessions sitting at a shell prompt are
    /// never offered as active Agent targets.
    static func isLiveForegroundSession(
        surface: Ghostty.SurfaceView,
        session: SessionSnapshot
    ) -> Bool {
        guard !surface.processExited, let model = surface.surfaceModel else {
            return false
        }
        let hookPGID: Int32? = {
            guard !session.isRemote,
                  let pid = session.cliPid,
                  pid > 0 else { return nil }
            let pgid = getpgid(pid)
            return pgid > 0 ? pgid : nil
        }()
        return isLiveForegroundSession(
            isRemote: session.isRemote,
            hookSource: session.source,
            hookPID: session.cliPid,
            hookPGID: hookPGID,
            foregroundPID: model.foregroundPID,
            foregroundExecutablePath: model.foregroundExecutablePath
        )
    }

    static func isLiveForegroundSession(
        isRemote: Bool,
        hookSource: String?,
        hookPID: Int32?,
        hookPGID: Int32?,
        foregroundPID: Int?,
        foregroundExecutablePath: String?
    ) -> Bool {
        if isRemote {
            let inLocalShell = foregroundExecutablePath
                .map(CLIProcessResolver.isInteractiveShell) ?? false
            return (foregroundPID ?? 0) > 0 && !inLocalShell
        }
        let resolution = CLIProcessResolver.currentAgentResolution(
            activeHookSource: hookSource,
            activeHookPID: hookPID,
            activeHookPGID: hookPGID,
            foregroundPID: foregroundPID,
            foregroundExecutablePath: foregroundExecutablePath
        )
        return resolution?.hookSessionMatchesForeground == true
    }

    static func liveSurface(
        agentID: String,
        sessionID: String,
        liveSurfaceID: String? = nil
    ) -> Ghostty.SurfaceView? {
        liveSessionMatch(
            agentID: agentID,
            sessionID: sessionID,
            liveSurfaceID: liveSurfaceID
        )?.surface
    }

    /// Fast, zero-IPC active-session surface lookup suitable for SwiftUI menu
    /// construction and batch filtering. Matches live foreground hooks, bound
    /// restored sessions, and in-flight visual Agent launches across all windows.
    static func activeSurface(for record: AgentSessionRecord) -> Ghostty.SurfaceView? {
        let expectedSource = record.source
        let expectedCanonical = AgentResumeCommand.canonicalAgentID(expectedSource.id)
        let sessionID = record.id
        let isPendingID = record.isSyntheticSessionID
        let targetSurfaceID = record.boundLiveSurfaceID

        var seenControllers = Set<ObjectIdentifier>()
        for window in NSApp.windows {
            guard let controller = window.windowController as? BaseTerminalController else { continue }
            guard seenControllers.insert(ObjectIdentifier(controller)).inserted else { continue }
            for surface in controller.surfaceTree where !surface.processExited {
                let surfaceUUID = surface.id.uuidString
                if let targetSurfaceID, surfaceUUID != targetSurfaceID {
                    continue
                }
                if let match = AdeckHUDManager.shared.session(forSurfaceId: surfaceUUID),
                   AgentSessionRecord.source(forSessionSource: match.session.source) == expectedSource,
                   isLiveForegroundSession(surface: surface, session: match.session) {
                    let displayID = match.session.displaySessionId(sessionId: match.sessionId)
                    if isPendingID || displayID == sessionID {
                        return surface
                    }
                }
                if let pending = controller.pendingVisualAgentLaunch,
                   !pending.isExpired,
                   pending.surfaceID == surfaceUUID,
                   AgentSessionRecord.source(forSessionSource: pending.sourceID) == expectedSource,
                   (isPendingID || targetSurfaceID == surfaceUUID) {
                    return surface
                }
                if !isPendingID,
                   let model = surface.surfaceModel,
                   let fgResolution = CLIProcessResolver.currentAgentResolution(
                       activeHookSource: nil,
                       activeHookPID: nil,
                       foregroundPID: model.foregroundPID,
                       foregroundExecutablePath: model.foregroundExecutablePath
                   ),
                   AgentSessionRecord.source(forSessionSource: fgResolution.source) == expectedSource {
                    if let restored = surface.restoredAgentSession,
                       AgentResumeCommand.canonicalAgentID(restored.agentID) == expectedCanonical,
                       restored.sessionID == sessionID {
                        return surface
                    }
                    if let saved = AdeckHUDManager.shared.restoredSession(forSurfaceId: surfaceUUID),
                       AgentResumeCommand.canonicalAgentID(
                           AgentSessionRecord.source(forSessionSource: saved.source).id
                       ) == expectedCanonical,
                       saved.sessionId == sessionID {
                        return surface
                    }
                }
            }
        }
        return nil
    }

    static func isActiveSession(_ record: AgentSessionRecord) -> Bool {
        if record.isSyntheticSessionID {
            return true
        }
        return activeSurface(for: record) != nil
    }

    /// Focuses the live terminal surface hosting this session, revealing the
    /// native terminal canvas if the hosting tab is currently in Visual Agent View.
    @discardableResult
    static func focusLiveSessionInTerminal(
        agentID: String,
        sessionID: String,
        liveSurfaceID: String? = nil
    ) -> Bool {
        guard let surface = liveSurface(
            agentID: agentID,
            sessionID: sessionID,
            liveSurfaceID: liveSurfaceID
        ) else {
            return false
        }
        if let controller = surface.window?.windowController as? BaseTerminalController,
           controller.visualAgentPresentation != nil {
            controller.showTerminalCanvas(focusing: surface)
        }
        surface.presentAndFocus()
        return true
    }

    @discardableResult
    static func focusLiveSession(
        agentID: String,
        sessionID: String,
        liveSurfaceID: String? = nil
    ) -> Bool {
        guard let surface = liveSurface(
            agentID: agentID,
            sessionID: sessionID,
            liveSurfaceID: liveSurfaceID
        ) else {
            return false
        }
        surface.presentAndFocus()
        return true
    }

    /// Sends a prompt or slash command directly into the running Agent's live
    /// terminal pane using bracketed-paste text delivery followed by Enter.
    /// When `onComplete` is supplied, it fires on the main actor with `true` once
    /// the trailing Enter key is dispatched, or `false` if the live surface was
    /// unavailable or exited before submission finished.
    @discardableResult
    static func sendMessageToLiveSession(
        _ text: String,
        agentID: String,
        sessionID: String,
        liveSurfaceID: String? = nil,
        focusTerminal: Bool = false,
        submitKey: AgentSubmitKey = .enter,
        onComplete: ((Bool) -> Void)? = nil
    ) -> Bool {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
              let surface = liveSurface(
                  agentID: agentID,
                  sessionID: sessionID,
                  liveSurfaceID: liveSurfaceID
              ),
              !surface.processExited,
              let model = surface.surfaceModel else {
            onComplete?(false)
            return false
        }

        if focusTerminal {
            surface.presentAndFocus()
        }

        model.sendText(normalized)
        // Give interactive TUI apps (Claude Code, Codex, Gemini, OpenCode, AGY)
        // a brief tick to process the bracketed-paste end sequence before
        // dispatching the submit key.
        let delay: TimeInterval = normalized.utf8.count > 2_048 ? 0.45 : 0.08
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak surface] in
            guard let surface, !surface.processExited,
                  let model = surface.surfaceModel else {
                onComplete?(false)
                return
            }
            Self.sendSubmitKey(submitKey, to: model)
            // Layer 4 post-send consumption verification: if the pasted text is
            // still sitting unsubmitted in the prompt line, retry the submit key
            // once without re-pasting.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak surface] in
                guard let surface, !surface.processExited,
                      let model = surface.surfaceModel else { return }
                let viewport = surface.visibleContentsSnapshot()
                if !TerminalInputGuard.didSubmitConsumeText(
                    afterViewport: viewport,
                    submittedText: normalized
                ) {
                    Self.sendSubmitKeyFallback(submitKey, to: model)
                }
            }
            onComplete?(true)
        }
        return true
    }

    /// Sends a standalone terminal-queue promotion keystroke (such as bare
    /// `Alt+M` / `\x1bm` for Antigravity CLI) without pasting any text.
    @discardableResult
    static func promoteTerminalQueue(
        agentID: String,
        sessionID: String,
        liveSurfaceID: String? = nil
    ) -> Bool {
        let policy = AgentInteractiveInputPolicyRegistry.policy(for: agentID)
        guard let promoteKey = policy.terminalQueuePromoteKey,
              let surface = liveSurface(
                  agentID: agentID,
                  sessionID: sessionID,
                  liveSurfaceID: liveSurfaceID
              ),
              !surface.processExited,
              let model = surface.surfaceModel else {
            return false
        }
        Self.sendSubmitKey(promoteKey, to: model)
        return true
    }

    private static func sendSubmitKey(_ key: AgentSubmitKey, to model: Ghostty.Surface) {
        switch key {
        case .enter:
            model.sendKeyEvent(.init(key: .enter))
        case .tab:
            model.sendKeyEvent(.init(key: .tab))
        case .altM:
            // Use Ghostty's raw `text:` binding action to write ESC+m directly
            // to the PTY without bracketed-paste framing or `macos-option-as-alt`
            // filtering (which drops programmatic `.alt` key events).
            if !model.perform(action: "text:\\x1bm") {
                model.sendKeyEvent(.init(
                    key: .m,
                    mods: .alt,
                    unshiftedCodepoint: UInt32(UnicodeScalar("m").value)
                ))
            }
        }
    }

    private static func sendSubmitKeyFallback(_ key: AgentSubmitKey, to model: Ghostty.Surface) {
        switch key {
        case .enter:
            model.sendKeyEvent(.init(key: .enter))
        case .tab:
            model.sendKeyEvent(.init(key: .tab))
        case .altM:
            _ = model.perform(action: "text:\\x1bm")
        }
    }

    /// Per-surface FIFO queue ensuring rapid interactive prompt keystroke
    /// sequences (such as multi-select checkbox clicks, inline write-in
    /// submission, and Prev/Next/Review toggles) never interleave arrow keys.
    private static var promptKeystrokeQueueTail: [UUID: Task<Void, Never>] = [:]

    private static func enqueuePromptAction(
        for surface: Ghostty.SurfaceView,
        _ operation: @escaping @MainActor (Ghostty.SurfaceView) async -> Void
    ) {
        let surfaceID = surface.id
        let previous = promptKeystrokeQueueTail[surfaceID]
        let task = Task { @MainActor [weak surface] in
            if let previous {
                await previous.value
            }
            guard let surface, !surface.processExited else { return }
            await operation(surface)
        }
        promptKeystrokeQueueTail[surfaceID] = task
        Task { @MainActor in
            await task.value
            if promptKeystrokeQueueTail[surfaceID] == task {
                promptKeystrokeQueueTail.removeValue(forKey: surfaceID)
            }
        }
    }

    /// Sends Escape (during normal generation) or Ctrl+C (when an interactive
    /// prompt/question wizard is active, where Escape only skips a question)
    /// to interrupt the active turn without killing the CLI session.
    @discardableResult
    static func interruptLiveSession(
        agentID: String,
        sessionID: String,
        liveSurfaceID: String? = nil,
        useCtrlC: Bool = false
    ) -> Bool {
        guard let surface = liveSurface(
            agentID: agentID,
            sessionID: sessionID,
            liveSurfaceID: liveSurfaceID
        ),
              let model = surface.surfaceModel else {
            return false
        }
        if useCtrlC {
            promptKeystrokeQueueTail[surface.id]?.cancel()
            promptKeystrokeQueueTail.removeValue(forKey: surface.id)
            model.sendKeyEvent(.init(
                key: .c,
                mods: .ctrl,
                unshiftedCodepoint: UInt32(UnicodeScalar("c").value)
            ))
            AdeckHUDManager.shared.noteSurfaceInterruptKey(
                surfaceId: surface.id.uuidString,
                kind: .ctrlC,
                isAtIdlePrompt: { [weak surface] in
                    surface?.surfaceModel?.isAtEmptyPrompt == true
                }
            )
        } else {
            model.sendKeyEvent(.init(key: .escape))
            AdeckHUDManager.shared.noteSurfaceInterruptKey(
                surfaceId: surface.id.uuidString,
                kind: .escape,
                isAtIdlePrompt: { [weak surface] in
                    surface?.surfaceModel?.isAtEmptyPrompt == true
                }
            )
        }
        return true
    }

    /// Sends Shift+Tab to cycle permission/execution modes inside interactive
    /// agent TUIs such as Claude Code and Codex.
    @discardableResult
    static func sendShiftTabToLiveSession(
        agentID: String,
        sessionID: String,
        liveSurfaceID: String? = nil
    ) -> Bool {
        guard let surface = liveSurface(
            agentID: agentID,
            sessionID: sessionID,
            liveSurfaceID: liveSurfaceID
        ),
              let model = surface.surfaceModel else {
            return false
        }
        model.sendKeyEvent(.init(key: .tab, mods: .shift))
        return true
    }

    /// Reads the live terminal's visible viewport text to detect interactive
    /// confirmation prompts (e.g. Claude Code's "Switch model?" dialog).
    static func liveViewportText(
        agentID: String,
        sessionID: String,
        liveSurfaceID: String? = nil,
        bypassCache: Bool = false
    ) -> String? {
        guard let surface = liveSurface(
            agentID: agentID,
            sessionID: sessionID,
            liveSurfaceID: liveSurfaceID
        ) else {
            return nil
        }
        if bypassCache {
            return surface.visibleContentsSnapshot()
        }
        let cached = surface.cachedVisibleContents.get()
        return cached.isEmpty ? surface.visibleContentsSnapshot() : cached
    }

    /// Navigates and confirms an option in an interactive TUI numbered choice
    /// prompt (such as Antigravity's `ask_question`, Claude Code's Ink
    /// SelectInput, or Codex's approval dialog).
    @discardableResult
    static func selectTerminalPromptOption(
        agentID: String,
        sessionID: String,
        liveSurfaceID: String? = nil,
        targetIndex: Int,
        currentIndex: Int,
        focusOnly: Bool = false,
        confirmKey: Ghostty.Input.Key = .enter
    ) -> Bool {
        guard let surface = liveSurface(
            agentID: agentID,
            sessionID: sessionID,
            liveSurfaceID: liveSurfaceID
        ),
              surface.surfaceModel != nil else {
            return false
        }

        let revealAndFocus: (Ghostty.SurfaceView) -> Void = { targetSurface in
            if let controller = targetSurface.window?.windowController as? BaseTerminalController,
               controller.visualAgentPresentation != nil {
                controller.showTerminalCanvas(focusing: targetSurface)
            }
            targetSurface.presentAndFocus()
        }

        let delta = targetIndex - currentIndex
        let steps = abs(delta)
        let arrowKey: Ghostty.Input.Key = delta >= 0 ? .arrowDown : .arrowUp

        enqueuePromptAction(for: surface) { targetSurface in
            guard let model = targetSurface.surfaceModel else { return }
            for step in 0..<steps {
                if step > 0 {
                    try? await Task.sleep(for: .milliseconds(28))
                    guard !targetSurface.processExited else { return }
                }
                model.sendKeyEvent(.init(key: arrowKey))
            }
            if steps > 0 {
                try? await Task.sleep(for: .milliseconds(42))
                guard !targetSurface.processExited else { return }
            }
            if focusOnly {
                revealAndFocus(targetSurface)
            } else {
                model.sendKeyEvent(.init(key: confirmKey))
            }
        }
        return true
    }

    /// Submits a custom free-text answer for a Write-in / Other / Type-something
    /// option directly to the bound terminal surface without leaving Visual Agent
    /// mode.
    @discardableResult
    static func submitTerminalPromptFreeText(
        _ text: String,
        agentID: String,
        sessionID: String,
        liveSurfaceID: String? = nil,
        targetIndex: Int,
        currentIndex: Int,
        optionLabel: String,
        onComplete: ((Bool) -> Void)? = nil
    ) -> Bool {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
              let surface = liveSurface(
                  agentID: agentID,
                  sessionID: sessionID,
                  liveSurfaceID: liveSurfaceID
              ),
              !surface.processExited,
              surface.surfaceModel != nil else {
            onComplete?(false)
            return false
        }

        let delta = targetIndex - currentIndex
        let steps = abs(delta)
        let arrowKey: Ghostty.Input.Key = delta >= 0 ? .arrowDown : .arrowUp
        let needsEnterToOpenInput = AgentTerminalPromptParser.freeTextOptionNeedsEnterToOpen(optionLabel)

        enqueuePromptAction(for: surface) { targetSurface in
            guard let model = targetSurface.surfaceModel else {
                onComplete?(false)
                return
            }
            for step in 0..<steps {
                if step > 0 {
                    try? await Task.sleep(for: .milliseconds(28))
                    guard !targetSurface.processExited else {
                        onComplete?(false)
                        return
                    }
                }
                model.sendKeyEvent(.init(key: arrowKey))
            }
            if steps > 0 {
                try? await Task.sleep(for: .milliseconds(55))
                guard !targetSurface.processExited else {
                    onComplete?(false)
                    return
                }
            }

            if needsEnterToOpenInput {
                let snapshot = (targetSurface.visibleContentsSnapshot() ?? "").lowercased()
                let alreadyInWriteIn = snapshot.contains("write-in reply")
                    || snapshot.contains("esc to discard")
                    || snapshot.contains("enter an answer")
                    || snapshot.contains("type your own answer")
                if !alreadyInWriteIn {
                    model.sendKeyEvent(.init(key: .enter))
                    try? await Task.sleep(for: .milliseconds(90))
                    guard !targetSurface.processExited else {
                        onComplete?(false)
                        return
                    }
                }
            }

            model.sendText(normalized)
            try? await Task.sleep(for: .milliseconds(65))
            guard !targetSurface.processExited else {
                onComplete?(false)
                return
            }
            model.sendKeyEvent(.init(key: .enter))
            onComplete?(true)
        }
        return true
    }

    /// Sends a single interactive navigation/control key (such as Left/Right
    /// arrow for multi-question prompts, Enter to submit, or Ctrl+R to review)
    /// to the bound live terminal surface.
    @discardableResult
    static func sendTerminalPromptKey(
        _ key: Ghostty.Input.Key,
        mods: Ghostty.Input.Mods = [],
        unshiftedCodepoint: UInt32 = 0,
        agentID: String,
        sessionID: String,
        liveSurfaceID: String? = nil
    ) -> Bool {
        guard let surface = liveSurface(
            agentID: agentID,
            sessionID: sessionID,
            liveSurfaceID: liveSurfaceID
        ),
              surface.surfaceModel != nil else {
            return false
        }
        enqueuePromptAction(for: surface) { targetSurface in
            guard let model = targetSurface.surfaceModel else { return }
            model.sendKeyEvent(.init(
                key: key,
                mods: mods,
                unshiftedCodepoint: unshiftedCodepoint
            ))
        }
        return true
    }

    /// Agents whose interactive TUI question picker keystrokes have been
    /// explicitly verified for safe PTY replay when no native protocol handler
    /// (Hook / HTTP plugin / JSON-RPC) is active.
    private nonisolated static let verifiedPTYQuestionAgentIDs: Set<String> = [
        "claude", "agy", "codex", "traecli", "cursor", "gemini"
    ]

    /// Evaluates whether PTY replay is safe for `agentID` given the current
    /// visible terminal snapshot, returning `nil` when allowed or a structured
    /// rejection code (`"question_terminal_required"` / `"question_prompt_not_visible"`)
    /// when the user should be guided to answer directly in Terminal instead of
    /// firing blind keystrokes into an incompatible TUI.
    nonisolated static func preflightTerminalQuestionSupport(
        agentID: String,
        viewportText: String
    ) -> String? {
        let canonical = AgentResumeCommand.canonicalAgentID(agentID)
        // OpenCode's TUI uses Enter to toggle multi-select, Tab to switch tabs,
        // and a textarea that captures Enter for newlines. When the native HTTP
        // plugin (`adeck-opencode.js`) did not intercept the question, refuse
        // fragile PTY replay cleanly instead of corrupting terminal input.
        if canonical == "opencode" {
            return "question_terminal_required"
        }
        if !verifiedPTYQuestionAgentIDs.contains(canonical)
            && AgentTerminalPromptParser.parse(viewportText: viewportText) == nil {
            return "question_terminal_required"
        }
        return nil
    }

    /// Submits structured single- or multi-question answers from a remote client
    /// (iOS/Web) to a live terminal-owned interactive picker (such as Antigravity
    /// `ask_question`, Claude Code `AskUserQuestion`, Codex/TraeCLI `request_user_input`,
    /// Cursor `askQuestion`, or Gemini `ask_user`) using serialized PTY keystroke
    /// choreography, or returns a structured rejection code when safe PTY replay
    /// is unsupported.
    @discardableResult
    static func submitTerminalQuestionAnswersDetailed(
        _ answers: [ChannelTerminalQuestionAnswer],
        agentID: String,
        sessionID: String,
        liveSurfaceID: String? = nil
    ) -> ChannelTerminalQuestionSubmitResult {
        guard !answers.isEmpty else {
            return .rejected(code: "invalid_agent_answer")
        }
        guard let surface = liveSurface(
            agentID: agentID,
            sessionID: sessionID,
            liveSurfaceID: liveSurfaceID
        ),
              !surface.processExited,
              surface.surfaceModel != nil else {
            return .rejected(code: "question_prompt_not_visible")
        }

        let initialScreen = surface.visibleContentsSnapshot() ?? ""
        if let rejectionCode = preflightTerminalQuestionSupport(
            agentID: agentID,
            viewportText: initialScreen
        ) {
            return .rejected(code: rejectionCode)
        }

        enqueuePromptAction(for: surface) { targetSurface in
            guard let model = targetSurface.surfaceModel else { return }

            let moveCursor: (Int, Int) async -> Bool = { from, to in
                let delta = to - from
                let steps = abs(delta)
                let arrowKey: Ghostty.Input.Key = delta >= 0 ? .arrowDown : .arrowUp
                for step in 0..<steps {
                    if step > 0 {
                        try? await Task.sleep(for: .milliseconds(28))
                        guard !targetSurface.processExited else { return false }
                    }
                    model.sendKeyEvent(.init(key: arrowKey))
                }
                if steps > 0 {
                    try? await Task.sleep(for: .milliseconds(48))
                    guard !targetSurface.processExited else { return false }
                }
                return true
            }

            let waitForScreenTransition: (String, AgentTerminalPrompt?, Int) async -> Bool = { previousScreen, previousPrompt, expectedNextQuestion in
                try? await Task.sleep(for: .milliseconds(120))
                guard !targetSurface.processExited else { return false }
                for _ in 0..<8 {
                    let currentScreen = targetSurface.visibleContentsSnapshot() ?? ""
                    let currentPrompt = AgentTerminalPromptParser.parse(viewportText: currentScreen)
                    if AgentTerminalPromptParser.hasPromptTransitioned(
                        from: previousPrompt,
                        previousScreen: previousScreen,
                        to: currentPrompt,
                        currentScreen: currentScreen,
                        expectedNextQuestion: expectedNextQuestion
                    ) {
                        // Allow one extra paint frame for Ink/TUI to finish drawing options.
                        try? await Task.sleep(for: .milliseconds(60))
                        return !targetSurface.processExited
                    }
                    try? await Task.sleep(for: .milliseconds(65))
                    guard !targetSurface.processExited else { return false }
                }
                return !targetSurface.processExited
            }

            for (qIdx, answer) in answers.enumerated() {
                guard !targetSurface.processExited else { return }

                let screen = targetSurface.visibleContentsSnapshot() ?? ""
                let parsedPrompt = AgentTerminalPromptParser.parse(viewportText: screen)
                if let progress = parsedPrompt?.questionProgress, progress.current > qIdx + 1 {
                    continue
                }

                let currentIndex: Int
                let freeTextIndex: Int
                let freeTextLabel: String
                let isNumberedPrompt: Bool
                if case let .numberedChoice(options, selectedIndex) = parsedPrompt?.kind {
                    isNumberedPrompt = true
                    currentIndex = selectedIndex
                    if let idx = options.firstIndex(where: \.opensFreeTextInput) {
                        freeTextIndex = idx
                        freeTextLabel = options[idx].label
                    } else {
                        freeTextIndex = max(0, answer.optionCount)
                        freeTextLabel = "Other"
                    }
                } else {
                    isNumberedPrompt = false
                    currentIndex = 0
                    freeTextIndex = max(0, answer.optionCount)
                    freeTextLabel = "Other"
                }

                let normalizedCustom = answer.customText?
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                // Pure free-text question with zero choice options (e.g. Gemini CLI
                // `ask_user` `type: "text"` or optionless `request_user_input`):
                // type directly into the active text field and submit with Enter.
                if answer.optionCount == 0,
                   !isNumberedPrompt,
                   let normalizedCustom,
                   !normalizedCustom.isEmpty {
                    model.sendText(normalizedCustom)
                    try? await Task.sleep(for: .milliseconds(65))
                    guard !targetSurface.processExited else { return }
                    model.sendKeyEvent(.init(key: .enter))
                } else if answer.isMultiSelect {
                    var cursor = currentIndex
                    let uniqueIndices = Array(Set(answer.optionIndices)).sorted()
                    for idx in uniqueIndices {
                        guard await moveCursor(cursor, idx) else { return }
                        model.sendKeyEvent(.init(key: .space))
                        cursor = idx
                        try? await Task.sleep(for: .milliseconds(45))
                        guard !targetSurface.processExited else { return }
                    }
                    if let normalizedCustom, !normalizedCustom.isEmpty {
                        guard await moveCursor(cursor, freeTextIndex) else { return }
                        if AgentTerminalPromptParser.freeTextOptionNeedsEnterToOpen(freeTextLabel) {
                            let snap = (targetSurface.visibleContentsSnapshot() ?? "").lowercased()
                            if !snap.contains("write-in reply")
                                && !snap.contains("esc to discard")
                                && !snap.contains("enter an answer")
                                && !snap.contains("type your own answer") {
                                model.sendKeyEvent(.init(key: .enter))
                                try? await Task.sleep(for: .milliseconds(90))
                                guard !targetSurface.processExited else { return }
                            }
                        }
                        model.sendText(normalizedCustom)
                        try? await Task.sleep(for: .milliseconds(65))
                        guard !targetSurface.processExited else { return }
                        model.sendKeyEvent(.init(key: .enter))
                    } else if let confirmIdx = AgentTerminalPromptParser.multiSelectConfirmOptionIndex(in: parsedPrompt) {
                        guard await moveCursor(cursor, confirmIdx) else { return }
                        model.sendKeyEvent(.init(key: .enter))
                    } else {
                        model.sendKeyEvent(.init(key: .enter))
                    }
                } else if let normalizedCustom, !normalizedCustom.isEmpty {
                    guard await moveCursor(currentIndex, freeTextIndex) else { return }
                    if AgentTerminalPromptParser.freeTextOptionNeedsEnterToOpen(freeTextLabel) {
                        let snap = (targetSurface.visibleContentsSnapshot() ?? "").lowercased()
                        if !snap.contains("write-in reply")
                            && !snap.contains("esc to discard")
                            && !snap.contains("enter an answer")
                            && !snap.contains("type your own answer") {
                            model.sendKeyEvent(.init(key: .enter))
                            try? await Task.sleep(for: .milliseconds(90))
                            guard !targetSurface.processExited else { return }
                        }
                    }
                    model.sendText(normalizedCustom)
                    try? await Task.sleep(for: .milliseconds(65))
                    guard !targetSurface.processExited else { return }
                    model.sendKeyEvent(.init(key: .enter))
                } else if let targetIdx = answer.optionIndices.first {
                    guard await moveCursor(currentIndex, targetIdx) else { return }
                    model.sendKeyEvent(.init(key: .enter))
                }

                if qIdx + 1 < answers.count {
                    guard await waitForScreenTransition(screen, parsedPrompt, qIdx + 2) else { return }
                }
            }

            // Poll briefly for a final multi-question Review/Submit confirmation screen
            // (Claude Code `1. Submit answers`, Antigravity `[Review]`, Codex/TraeCLI
            // `Submit with N unanswered`, or Gemini `Review` screen) and confirm it.
            try? await Task.sleep(for: .milliseconds(150))
            for attempt in 0..<8 {
                guard !targetSurface.processExited else { return }
                let finalScreen = targetSurface.visibleContentsSnapshot() ?? ""
                if let submitAction = AgentTerminalPromptParser.finalSubmitAction(in: finalScreen) {
                    switch submitAction {
                    case .pressEnter:
                        model.sendKeyEvent(.init(key: .enter))
                    case .selectNumberedOption(let targetIndex, let currentIndex):
                        if targetIndex != currentIndex {
                            guard await moveCursor(currentIndex, targetIndex) else { return }
                        }
                        model.sendKeyEvent(.init(key: .enter))
                    }
                    return
                }
                // If no interactive prompt remains after the initial paint window
                // (e.g. a single-question picker already auto-submitted), stop early.
                if attempt >= 2 && AgentTerminalPromptParser.parse(viewportText: finalScreen) == nil {
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        return .submitted
    }

    @discardableResult
    static func submitTerminalQuestionAnswers(
        _ answers: [ChannelTerminalQuestionAnswer],
        agentID: String,
        sessionID: String,
        liveSurfaceID: String? = nil
    ) -> Bool {
        submitTerminalQuestionAnswersDetailed(
            answers,
            agentID: agentID,
            sessionID: sessionID,
            liveSurfaceID: liveSurfaceID
        ) == .submitted
    }

    /// Responds to a simple `[Y/n]` / `(y/n)` interactive terminal prompt.
    @discardableResult
    static func sendTerminalYesNo(
        agentID: String,
        sessionID: String,
        liveSurfaceID: String? = nil,
        confirmed: Bool
    ) -> Bool {
        sendMessageToLiveSession(
            confirmed ? "y" : "n",
            agentID: agentID,
            sessionID: sessionID,
            liveSurfaceID: liveSurfaceID,
            focusTerminal: false
        )
    }

    static func copySessionID(_ sessionID: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(sessionID, forType: .string)
    }

    static func copySessionID(from controller: BaseTerminalController?) {
        guard let binding = binding(for: controller) else { return }
        copySessionID(binding.sessionID)
    }

    /// Copies the shell-safe resume command for `record`, preserving its live or
    /// stored permission mode and safe launch flags.
    static func copyResumeCommand(for record: AgentSessionRecord) {
        let remoteHostKey: String? = record.isRemote
            ? (record.remoteEndpoint?.hostKey ?? record.remoteEndpoint?.displayHost ?? "remote")
            : nil
        copyResumeCommand(
            agentID: record.source.id,
            sessionID: record.id,
            transcriptPath: record.transcriptPath,
            isRemote: record.isRemote,
            remoteHostKey: remoteHostKey,
            liveSurface: activeSurface(for: record)
        )
    }

    static func copyResumeCommand(from controller: BaseTerminalController?) {
        guard let binding = binding(for: controller) else { return }
        let hookMatch = AdeckHUDManager.shared.session(forSurfaceId: binding.surface.id.uuidString)
        let isRemote = hookMatch?.session.isRemote == true
        let remoteHostKey = hookMatch?.session.remoteHostName
        copyResumeCommand(
            agentID: binding.agentID,
            sessionID: binding.sessionID,
            transcriptPath: hookMatch?.session.transcriptPath,
            isRemote: isRemote,
            remoteHostKey: remoteHostKey,
            liveSurface: binding.surface
        )
    }

    static func copyResumeCommand(
        agentID: String,
        sessionID: String,
        transcriptPath: String? = nil,
        isRemote: Bool = false,
        remoteHostKey: String? = nil,
        liveSurface: Ghostty.SurfaceView? = nil
    ) {
        let canonical = AgentResumeCommand.canonicalAgentID(agentID)
        guard AgentResumeCommand.command(agentID: canonical, sessionID: sessionID) != nil else {
            return
        }
        Task { @MainActor in
            let profile = await AgentSessionLaunchProfileStore.shared.resolveProfile(
                agentID: canonical,
                sessionID: sessionID,
                transcriptPath: transcriptPath,
                isRemote: isRemote,
                remoteHostKey: remoteHostKey,
                liveSurface: liveSurface
            )
            let command = await Task.detached(priority: .userInitiated) {
                AgentResumeCommand.buildCommand(
                    agentID: canonical,
                    sessionID: sessionID,
                    profile: profile
                ) ?? AgentResumeCommand.command(agentID: canonical, sessionID: sessionID)
            }.value
            guard let command, !command.isEmpty else { return }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(command, forType: .string)
        }
    }

    static func forkSession(
        from controller: BaseTerminalController?,
        target: AgentSessionLaunchTarget = .newTerminal
    ) {
        guard let binding = binding(for: controller),
              binding.forkCommand != nil else { return }
        let hookMatch = AdeckHUDManager.shared.session(forSurfaceId: binding.surface.id.uuidString)
        let isRemote = hookMatch?.session.isRemote == true
        let remoteEndpoint: RemoteWorkspaceEndpoint? = isRemote
            ? WorkspaceTargetResolver.resolve(for: binding.surface)?.remoteEndpoint
            : nil
        forkSession(
            agentID: binding.agentID,
            sessionID: binding.sessionID,
            workingDirectory: binding.cwd,
            remoteEndpoint: remoteEndpoint,
            transcriptPath: hookMatch?.session.transcriptPath,
            target: target,
            anchorWindow: binding.surface.window,
            liveSurface: binding.surface
        )
    }

    /// Resumes an existing session in the requested target (current idle terminal,
    /// new terminal tab, or Visual Agent Mode), preserving its recorded permissions
    /// and safe launch arguments and executing automatically.
    static func resumeSession(
        _ record: AgentSessionRecord,
        workingDirectory: String?,
        target: AgentSessionLaunchTarget = .newTerminal,
        anchorWindow: NSWindow? = nil
    ) {
        resumeSession(
            agentID: record.source.id,
            sessionID: record.id,
            workingDirectory: workingDirectory,
            remoteEndpoint: record.remoteEndpoint,
            transcriptPath: record.transcriptPath,
            record: record,
            target: target,
            anchorWindow: anchorWindow
        )
    }

    /// Focus an already-running terminal hosting this session, or execute the CLI's
    /// resume-by-id command with preserved permissions in the selected target.
    static func resumeSession(
        agentID: String,
        sessionID: String,
        workingDirectory: String?,
        remoteEndpoint: RemoteWorkspaceEndpoint? = nil,
        transcriptPath: String? = nil,
        record: AgentSessionRecord? = nil,
        target: AgentSessionLaunchTarget = .newTerminal,
        anchorWindow: NSWindow? = nil
    ) {
        if let liveSurface = liveSurface(agentID: agentID, sessionID: sessionID) {
            if target == .visual,
               let controller = liveSurface.window?.windowController as? TerminalController,
               let record {
                if let window = liveSurface.window {
                    NSApp.activate(ignoringOtherApps: true)
                    if let tabGroup = window.tabGroup, tabGroup.selectedWindow != window {
                        tabGroup.selectedWindow = window
                    }
                    window.makeKeyAndOrderFront(nil)
                }
                if !controller.isShowingVisualSession(forSurfaceID: liveSurface.id) {
                    controller.presentVisualAgentSession(
                        record: record.withLiveSurfaceID(liveSurface.id.uuidString, isRunning: true),
                        workingDirectory: record.isRemote ? nil : workingDirectory,
                        targetSurfaceID: liveSurface.id
                    )
                } else if controller.focusedSurface !== liveSurface {
                    controller.focusedSurfaceDidChange(to: liveSurface)
                }
                return
            }
            liveSurface.presentAndFocus()
            return
        }

        let canonical = AgentResumeCommand.canonicalAgentID(agentID)
        guard AgentResumeCommand.command(agentID: canonical, sessionID: sessionID) != nil else {
            return
        }
        let remoteHostKey = remoteEndpoint?.hostKey ?? remoteEndpoint?.displayHost
        let isRemote = remoteEndpoint != nil || record?.isRemote == true
        let capturedIdleSurface: Ghostty.SurfaceView? = (target == .currentTerminal)
            ? idleSurface(in: anchorWindow)
            : nil

        Task { @MainActor in
            let profile = await AgentSessionLaunchProfileStore.shared.resolveProfile(
                agentID: canonical,
                sessionID: sessionID,
                transcriptPath: transcriptPath ?? record?.transcriptPath,
                isRemote: isRemote,
                remoteHostKey: remoteHostKey
            )
            let command = await Task.detached(priority: .userInitiated) {
                AgentResumeCommand.buildCommand(
                    agentID: canonical,
                    sessionID: sessionID,
                    profile: profile
                ) ?? AgentResumeCommand.command(agentID: canonical, sessionID: sessionID)
            }.value
            guard let command, !command.isEmpty else { return }

            switch target {
            case .currentTerminal:
                if let surface = capturedIdleSurface,
                   let controller = surface.window?.windowController as? BaseTerminalController,
                   idleSurface(in: controller) === surface {
                    runCommandInIdleSurface(
                        command,
                        surface: surface,
                        workingDirectory: workingDirectory,
                        remoteEndpoint: remoteEndpoint
                    )
                    return
                }
                // Fall back to a new tab if the terminal became busy while resolving.
                executeInNewTerminalTab(
                    command,
                    workingDirectory: workingDirectory,
                    remoteEndpoint: remoteEndpoint,
                    anchorWindow: anchorWindow
                )

            case .newTerminal:
                executeInNewTerminalTab(
                    command,
                    workingDirectory: workingDirectory,
                    remoteEndpoint: remoteEndpoint,
                    anchorWindow: anchorWindow
                )

            case .visual:
                let source = AgentSessionRecord.source(forSessionSource: canonical)
                let resolvedRecord = record
                    ?? AgentSessionScanner.cachedSession(source: source, sessionID: sessionID)
                    ?? AgentSessionRecord(
                        id: sessionID,
                        source: source,
                        title: "",
                        transcriptPath: transcriptPath ?? "",
                        lastModified: Date(),
                        isRunning: false,
                        isRemote: isRemote,
                        remoteEndpoint: remoteEndpoint
                    )
                VisualAgentSessionLauncher.resumeInNewVisualTab(
                    record: resolvedRecord,
                    workingDirectory: workingDirectory,
                    remoteEndpoint: remoteEndpoint,
                    command: command,
                    profile: profile,
                    anchorWindow: anchorWindow
                )
            }
        }
    }

    /// Forks an existing session in the requested target, preserving its live or
    /// recorded permissions and safe launch flags and executing automatically.
    static func forkSession(
        _ record: AgentSessionRecord,
        workingDirectory: String?,
        target: AgentSessionLaunchTarget = .newTerminal,
        anchorWindow: NSWindow? = nil
    ) {
        forkSession(
            agentID: record.source.id,
            sessionID: record.id,
            workingDirectory: workingDirectory,
            remoteEndpoint: record.remoteEndpoint,
            transcriptPath: record.transcriptPath,
            target: target,
            anchorWindow: anchorWindow,
            liveSurface: activeSurface(for: record)
        )
    }

    /// Executes the CLI's fork-by-id command with preserved permissions in the selected target.
    static func forkSession(
        agentID: String,
        sessionID: String,
        workingDirectory: String?,
        remoteEndpoint: RemoteWorkspaceEndpoint? = nil,
        transcriptPath: String? = nil,
        target: AgentSessionLaunchTarget = .newTerminal,
        anchorWindow: NSWindow? = nil,
        liveSurface: Ghostty.SurfaceView? = nil
    ) {
        let canonical = AgentResumeCommand.canonicalAgentID(agentID)
        guard AgentResumeCommand.forkCommand(agentID: canonical, sessionID: sessionID) != nil else {
            return
        }
        let remoteHostKey = remoteEndpoint?.hostKey ?? remoteEndpoint?.displayHost
        let isRemote = remoteEndpoint != nil
        let capturedIdleSurface: Ghostty.SurfaceView? = (target == .currentTerminal)
            ? idleSurface(in: anchorWindow)
            : nil

        Task { @MainActor in
            let profile = await AgentSessionLaunchProfileStore.shared.resolveProfile(
                agentID: canonical,
                sessionID: sessionID,
                transcriptPath: transcriptPath,
                isRemote: isRemote,
                remoteHostKey: remoteHostKey,
                liveSurface: liveSurface
            )
            let command = await Task.detached(priority: .userInitiated) {
                AgentResumeCommand.buildForkCommand(
                    agentID: canonical,
                    sessionID: sessionID,
                    profile: profile
                ) ?? AgentResumeCommand.forkCommand(agentID: canonical, sessionID: sessionID)
            }.value
            guard let command, !command.isEmpty else { return }

            switch target {
            case .currentTerminal:
                if let surface = capturedIdleSurface,
                   let controller = surface.window?.windowController as? BaseTerminalController,
                   idleSurface(in: controller) === surface {
                    runCommandInIdleSurface(
                        command,
                        surface: surface,
                        workingDirectory: workingDirectory,
                        remoteEndpoint: remoteEndpoint
                    )
                    return
                }
                executeInNewTerminalTab(
                    command,
                    workingDirectory: workingDirectory,
                    remoteEndpoint: remoteEndpoint,
                    anchorWindow: anchorWindow
                )

            case .newTerminal:
                executeInNewTerminalTab(
                    command,
                    workingDirectory: workingDirectory,
                    remoteEndpoint: remoteEndpoint,
                    anchorWindow: anchorWindow
                )

            case .visual:
                VisualAgentSessionLauncher.forkInNewVisualTab(
                    agentID: canonical,
                    workingDirectory: workingDirectory,
                    remoteEndpoint: remoteEndpoint,
                    command: command,
                    profile: profile,
                    anchorWindow: anchorWindow
                )
            }
        }
    }

    private static func runCommandInIdleSurface(
        _ command: String,
        surface: Ghostty.SurfaceView,
        workingDirectory: String?,
        remoteEndpoint: RemoteWorkspaceEndpoint?
    ) {
        guard !surface.processExited, let model = surface.surfaceModel else { return }
        let effectiveCommand = currentTerminalCommand(
            command,
            workingDirectory: workingDirectory,
            currentDirectory: surface.effectivePwd,
            remoteEndpoint: remoteEndpoint
        )
        surface.disarmRestoredResumeQuickRecall()
        surface.presentAndFocus()
        model.sendText(effectiveCommand)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) { [weak surface] in
            guard let surface, !surface.processExited else { return }
            surface.surfaceModel?.sendKeyEvent(.init(key: .enter))
        }
    }

    private static func executeInNewTerminalTab(
        _ command: String,
        workingDirectory: String?,
        remoteEndpoint: RemoteWorkspaceEndpoint?,
        anchorWindow: NSWindow?
    ) {
        let anchorSurface = (anchorWindow?.windowController as? TerminalController)
            .flatMap { $0.focusedSurface ?? $0.surfaceTree.first }
        if let remoteEndpoint {
            let sshCommand = remoteSSHCommand(
                command,
                endpoint: remoteEndpoint,
                remoteDirectory: workingDirectory
            )
            openCommandInNewTab(
                sshCommand,
                workingDirectory: nil,
                from: anchorSurface,
                autoExecute: true
            )
            return
        }
        openCommandInNewTab(
            command,
            workingDirectory: workingDirectory,
            from: anchorSurface,
            autoExecute: true
        )
    }

    /// Build a remote SSH command line that opens an interactive login shell
    /// in the session's remote directory and runs `command`.
    static func remoteSSHCommand(
        _ command: String,
        endpoint: RemoteWorkspaceEndpoint,
        remoteDirectory: String?
    ) -> String {
        let dir = (remoteDirectory?.isEmpty == false ? remoteDirectory! : endpoint.remotePath)
        let cdPrefix: String
        if dir.isEmpty || dir == "~" {
            cdPrefix = ""
        } else if dir.hasPrefix("~/") {
            cdPrefix = "cd \"$HOME\"/\(RemoteSSHExecutor.shellQuote(String(dir.dropFirst(2)))) && "
        } else {
            cdPrefix = "cd \(RemoteSSHExecutor.shellQuote(dir)) && "
        }
        let remotePayload = "\(cdPrefix)\(command); exec ${SHELL:-/bin/sh} -l"
        var parts = ["ssh", "-t"]
        if let port = endpoint.port, (1...65535).contains(port), port != 22 {
            parts += ["-p", String(port)]
        }
        parts += [RemoteSSHExecutor.shellQuote(endpoint.sshTarget), RemoteSSHExecutor.shellQuote(remotePayload)]
        return parts.joined(separator: " ")
    }

    /// Open a terminal in a new tab of `surface`'s window (falling back to the
    /// key terminal window, then a new window) and execute (or type) `command`.
    static func openCommandInNewTab(
        _ command: String,
        workingDirectory: String?,
        from surface: Ghostty.SurfaceView?,
        autoExecute: Bool = true
    ) {
        var config = Ghostty.SurfaceConfiguration()
        if let workingDirectory, !workingDirectory.isEmpty {
            config.workingDirectory = workingDirectory
        }
        config.initialInput = autoExecute
            ? (command.hasSuffix("\n") ? command : command + "\n")
            : command

        let parent = surface ?? parentSurface()
        if let parent, parent.window?.windowController is TerminalController {
            AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: parent.window)
            NotificationCenter.default.post(
                name: Ghostty.Notification.ghosttyNewTab,
                object: parent,
                userInfo: [Ghostty.Notification.NewSurfaceConfigKey: config]
            )
            return
        }

        NotificationCenter.default.post(
            name: Ghostty.Notification.ghosttyNewWindow,
            object: nil,
            userInfo: [Ghostty.Notification.NewSurfaceConfigKey: config]
        )
    }

    /// Prefer the window that produced the current event (sidebar click), then
    /// the key window, then any regular terminal window.
    static func parentSurface() -> Ghostty.SurfaceView? {
        var seen = Set<ObjectIdentifier>()
        let candidates =
            [NSApp.currentEvent?.window, NSApp.keyWindow].compactMap { $0 } + NSApp.windows
        for window in candidates {
            let id = ObjectIdentifier(window)
            guard seen.insert(id).inserted else { continue }
            guard let controller = window.windowController as? TerminalController else { continue }
            if let surface = controller.focusedSurface ?? controller.surfaceTree.first {
                return surface
            }
        }
        return nil
    }
}

/// Canonical, zero-I/O display-title and disambiguation formatter for live Agent
/// sessions across target pickers, resource rows, hover cards, and jump lists.
@MainActor
enum AgentTargetLabelFormatter {
    static func resolvedSessionTitle(
        sourceID: String,
        sessionID: String,
        session: SessionSnapshot?,
        controllerTitleOverride: String? = nil,
        surfaceTitle: String? = nil
    ) -> String? {
        if !sessionID.isEmpty {
            let key = AgentSessionCustomTitleStore.key(
                sourceID: sourceID,
                sessionID: sessionID,
                remoteHostKey: session?.remoteHostName
            )
            if let custom = AgentSessionCustomTitleStore.shared.title(forKey: key) {
                return truncated(custom, maxLength: 44)
            }
        }
        if let title = normalized(session?.sessionTitle) {
            return truncated(title, maxLength: 44)
        }
        if !sessionID.isEmpty,
           let stored = normalized(AgentSessionTitleStore.shared.title(forSessionID: sessionID)) {
            return truncated(stored, maxLength: 44)
        }
        if let overrideTitle = normalized(controllerTitleOverride) {
            return truncated(overrideTitle, maxLength: 44)
        }
        if let surfaceTitle,
           let usable = normalized(AgentSessionTitleStore.usableTitle(surfaceTitle)) {
            return truncated(usable, maxLength: 44)
        }
        if let prompt = normalized(session?.lastUserPrompt) {
            return truncated(prompt, maxLength: 38)
        }
        return nil
    }

    static func workspaceLabel(cwd: String?, remoteHost: String?) -> String? {
        guard let cwd = normalized(cwd) else {
            if let host = normalized(remoteHost) {
                return RemoteWorkspaceEndpoint.formatHostLabel(host)
            }
            return nil
        }
        let host = normalized(remoteHost)
        let key = TabGroupCustomizationStore.key(path: cwd, host: host)
        let baseName: String
        if let custom = normalized(TabGroupCustomizationStore.shared.name(for: key)) {
            baseName = custom
        } else {
            let leaf = URL(fileURLWithPath: cwd).lastPathComponent
            baseName = leaf.isEmpty ? cwd : leaf
        }
        if let host {
            return "\(baseName)@\(host)"
        }
        return baseName
    }

    static func shortStatusLabel(for status: AgentStatus) -> String {
        switch status {
        case .running, .processing:
            String(localized: "Running")
        case .waitingApproval:
            String(localized: "Waiting Approval")
        case .waitingQuestion:
            String(localized: "Waiting Input")
        case .errored:
            String(localized: "Error")
        case .idle:
            String(localized: "Idle")
        }
    }

    static func shortSessionSuffix(_ sessionID: String) -> String? {
        let trimmed = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return "#\(trimmed.suffix(4))"
    }

    /// Formats a menu/picker title such as:
    /// `"Fix login · Antigravity · adeck (Running)"` or
    /// `"Antigravity · adeck (Idle)"`.
    static func menuLabel(
        sessionTitle: String?,
        agentDisplayName: String,
        workspaceLabel: String?,
        status: AgentStatus?
    ) -> String {
        var parts: [String] = []
        if let sessionTitle = normalized(sessionTitle) {
            parts.append(sessionTitle)
        }
        parts.append(agentDisplayName)
        if let workspaceLabel = normalized(workspaceLabel) {
            parts.append(workspaceLabel)
        }
        let base = parts.joined(separator: " · ")
        if let status {
            return "\(base) (\(shortStatusLabel(for: status)))"
        }
        return base
    }

    /// Appends `#xxxx` short session suffixes only for entries whose base labels
    /// still collide, keeping unique rows clean while guaranteeing disambiguation.
    static func disambiguatedLabels(
        baseLabels: [String],
        sessionIDs: [String]
    ) -> [String] {
        var counts: [String: Int] = [:]
        for label in baseLabels {
            counts[label, default: 0] += 1
        }
        return zip(baseLabels, sessionIDs).map { label, sessionID in
            if (counts[label] ?? 0) > 1, let suffix = shortSessionSuffix(sessionID) {
                return "\(label) \(suffix)"
            }
            return label
        }
    }

    private static func normalized(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.isEmpty ? nil : collapsed
    }

    private static func truncated(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength, maxLength > 1 else { return text }
        return String(text.prefix(maxLength - 1)) + "…"
    }
}
