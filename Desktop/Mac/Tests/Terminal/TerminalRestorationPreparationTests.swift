import AppKit
import Foundation
import Testing
import AdeckCore
@testable import Adeck

@Suite
struct TerminalRestorationPreparationTests {
    @Test func backgroundPreparationPreservesHistoryAndNormalizesPlaintext() async throws {
        let id = UUID().uuidString
        let surface: [String: Any] = [
            "uuid": id, "pwd": "/tmp", "title": "Saved title", "isUserSetTitle": true,
            "scrollback": "first line\nsecond line",
            "commandHistory": [["command": "pwd", "cwdAfter": "/tmp", "directoryChanged": false]],
            "resumeAgentID": "test-agent", "resumeSessionID": "saved-session",
            "restoreSavedAtSecs": 123
        ]
        let payload = try makePayload(root: ["view": surface])
        let prepared = try await Task.detached { try PreparedTerminalTabRestoration(payload: payload) }.value
        let snapshot = try #require(prepared.surfaces.first)
        #expect(snapshot.uuidString == id)
        #expect(snapshot.workingDirectory == "/tmp")
        #expect(snapshot.title == "Saved title")
        #expect(snapshot.isUserSetTitle)
        #expect(snapshot.scrollback == "first line\r\nsecond line\r\n\u{1B}[0m")
        #expect(snapshot.history.first?.command == "pwd")
        #expect(snapshot.history.first?.cwdAfter == "/tmp")
        #expect(snapshot.savedAtSecs == 123)
        #expect(snapshot.resumeAgentID == "test-agent")
        #expect(snapshot.resumeSessionID == "saved-session")
    }

    @Test func styledOutputIsNotNormalizedAgain() throws {
        let styled = "\u{1B}[32mstyled\r\noutput\r\n"
        let payload = try makePayload(root: ["view": [
            "uuid": UUID().uuidString, "pwd": NSNull(), "scrollbackVT": styled, "scrollback": "plain"
        ]])
        let prepared = try PreparedTerminalTabRestoration(payload: payload)
        #expect(prepared.surfaces.first?.scrollback == styled + "\u{1B}[0m")
    }

    @Test func backgroundPreparationKeepsSplitOrderAndUnknownMetadata() async throws {
        let left = UUID().uuidString
        let right = UUID().uuidString
        let payload = try makePayload(root: ["split": [
            "direction": ["vertical": [:]], "ratio": 0.4,
            "left": ["view": ["uuid": left, "pwd": "/left"]],
            "right": ["view": ["uuid": right, "pwd": "/right"]]
        ]])
        let prepared = try await Task.detached { try PreparedTerminalTabRestoration(payload: payload) }.value
        #expect(prepared.surfaces.map(\.uuidString) == [left, right])
        let roundTrip = try JSONDecoder().decode(SessionPersistence.JSONValue.self, from: prepared.data)
        #expect(roundTrip == payload)
        #expect(roundTrip.objectValue?["futureField"]?.stringValue == "kept")
    }

    @Test func duplicateSurfaceIdentifiersFailBeforeCreatingViews() throws {
        let id = UUID().uuidString
        let payload = try makePayload(root: ["split": [
            "left": ["view": ["uuid": id, "pwd": "/tmp"]],
            "right": ["view": ["uuid": id, "pwd": "/tmp"]]
        ]])
        #expect(throws: DecodingError.self) { try PreparedTerminalTabRestoration(payload: payload) }
    }

    @Test func resumeTargetUsesSavedIdentityWithoutCommandHistory() throws {
        let payload = try makePayload(root: ["view": [
            "uuid": UUID().uuidString, "pwd": "/tmp", "title": "Saved agent task",
            "resumeAgentID": "codex", "resumeSessionID": "saved-session"
        ]])
        let snapshot = try #require(PreparedTerminalTabRestoration(payload: payload).surfaces.first)
        #expect(snapshot.history.isEmpty)
        let session = try #require(TerminalRestoredAgentSession(
            agentID: snapshot.resumeAgentID, sessionID: snapshot.resumeSessionID, title: snapshot.title))
        #expect(session.agentID == "codex")
        #expect(session.sessionID == "saved-session")
        #expect(session.command == "codex resume saved-session")
    }

    @Test func resumeTargetValidatesIdentifiersAndAllowsEmptyTitle() throws {
        let invalid: [(String?, String?, String?)] = [
            (nil, "session", "Task"), ("", "session", "Task"), (" \n", "session", "Task"),
            ("codex", nil, "Task"), ("codex", "", "Task"), ("codex", " \n", "Task"),
            ("unknown-agent", "session", "Task"), ("xcode", "session", "Task")
        ]
        for (agentID, sessionID, title) in invalid {
            #expect(TerminalRestoredAgentSession(
                agentID: agentID, sessionID: sessionID, title: title) == nil)
        }

        // Empty or nil titles must not discard valid resume hints.
        let untitled = try #require(TerminalRestoredAgentSession(
            agentID: "codex", sessionID: "session-1", title: nil,
            wasAgentRunningAtSave: true,
            launchArguments: ["--full-auto"]
        ))
        #expect(untitled.wasAgentRunningAtSave)
        #expect(untitled.command == "codex --full-auto resume session-1")

        let opencode = try #require(TerminalRestoredAgentSession(
            agentID: "opencode", sessionID: "sess-oc", title: ""
        ))
        #expect(opencode.command == "opencode --session sess-oc")
    }

    @Test func snapshotDecodesLiveAgentRunningFlagsAndBackwardCompatiblePayloads() throws {
        let livePayload = try makePayload(root: ["view": [
            "uuid": UUID().uuidString,
            "pwd": "/tmp/proj",
            "resumeAgentID": "claude",
            "resumeSessionID": "sid-42",
            "wasAgentRunningAtSave": true,
            "resumeLaunchArguments": ["--dangerously-skip-permissions", "--model", "opus"],
            "resumePermissionMode": "fullAccess"
        ]])
        let livePrepared = try PreparedTerminalTabRestoration(payload: livePayload)
        let liveSnap = try #require(livePrepared.surfaces.first)
        #expect(liveSnap.wasAgentRunningAtSave)
        #expect(liveSnap.resumeLaunchArguments == ["--dangerously-skip-permissions", "--model", "opus"])
        #expect(liveSnap.resumePermissionMode == "fullAccess")

        let tabState = try JSONDecoder().decode(
            SessionPersistence.PersistedTabState.self,
            from: try JSONEncoder().encode(livePayload)
        )
        #expect(tabState.hasLiveRunningAgent)

        let legacyPayload = try makePayload(root: ["view": [
            "uuid": UUID().uuidString,
            "pwd": "/tmp/proj",
            "resumeAgentID": "claude",
            "resumeSessionID": "sid-legacy"
        ]])
        let legacySnap = try #require(PreparedTerminalTabRestoration(payload: legacyPayload).surfaces.first)
        #expect(!legacySnap.wasAgentRunningAtSave)
        #expect(legacySnap.resumeLaunchArguments.isEmpty)
        let legacyTab = try JSONDecoder().decode(
            SessionPersistence.PersistedTabState.self,
            from: try JSONEncoder().encode(legacyPayload)
        )
        #expect(!legacyTab.hasLiveRunningAgent)
    }

    @Test func resumeTargetNormalizesSavedIdentifiers() throws {
        let session = try #require(TerminalRestoredAgentSession(
            agentID: " codex\n", sessionID: " saved-session\n", title: "Task"))
        #expect(session.agentID == "codex")
        #expect(session.sessionID == "saved-session")
        #expect(session.command == "codex resume saved-session")
    }

    @Test func deferredSaveBackfillsSavedAgentMetadataWithoutReplacingExplicitHints() throws {
        let left = UUID().uuidString
        let right = UUID().uuidString
        let payload = try makePayload(root: ["split": [
            "direction": ["vertical": [:]], "ratio": 0.5,
            "left": ["view": ["uuid": left, "pwd": "/left", "title": "Saved task"]],
            "right": ["view": ["uuid": right, "pwd": "/right",
                "resumeAgentID": "codex", "resumeSessionID": "explicit-session"]]
        ]])
        let state = try JSONDecoder().decode(SessionPersistence.PersistedTabState.self,
            from: JSONEncoder().encode(payload))
        let saved = try #require(RestoredAgentSession(
            surfaceId: left, sessionId: "routing-key", providerSessionId: "saved-provider-session",
            source: "claude", lastActivity: .distantPast, permissionMode: "bypassPermissions"))
        let other = try #require(RestoredAgentSession(
            surfaceId: right, sessionId: "older-session", providerSessionId: nil,
            source: "claude", lastActivity: .distantPast, permissionMode: "plan"))
        let index = RestoredAgentSession.latestBySurface([saved, other])
        let merged = try #require(state.mergingSavedAgentSessionHints { index[$0] }.deferredPayload)
        let prepared = try PreparedTerminalTabRestoration(payload: merged)
        #expect(prepared.surfaces[0].resumeAgentID == "claude")
        #expect(prepared.surfaces[0].resumeSessionID == "saved-provider-session")
        #expect(prepared.surfaces[0].resumePermissionMode == "bypassPermissions")
        let restoredLeft = try #require(TerminalRestoredAgentSession(
            agentID: prepared.surfaces[0].resumeAgentID,
            sessionID: prepared.surfaces[0].resumeSessionID,
            permissionMode: prepared.surfaces[0].resumePermissionMode
        ))
        #expect(restoredLeft.command == "claude --resume saved-provider-session --dangerously-skip-permissions")
        #expect(prepared.surfaces[1].resumeAgentID == "codex")
        #expect(prepared.surfaces[1].resumeSessionID == "explicit-session")
        #expect(prepared.surfaces[1].resumePermissionMode == nil)
        #expect(merged.objectValue?["futureField"]?.stringValue == "kept")
    }

    @Test func resumeTargetQuotesSessionIdentifiers() throws {
        let session = try #require(TerminalRestoredAgentSession(
            agentID: "codex", sessionID: "session; echo $HOME", title: "Task"))
        #expect(session.sessionID == "session; echo $HOME")
        #expect(session.command == "codex resume 'session; echo $HOME'")
    }

    @Test func resumeTargetRejectsEmbeddedControlCharacters() {
        for sessionID in ["session\ncommand", "session\rcommand", "session\u{15}command", "session\tcommand"] {
            #expect(TerminalRestoredAgentSession(
                agentID: "codex", sessionID: sessionID, title: "Task") == nil)
        }
    }

    @Test func resumeTargetRejectsSyntheticSessionIDs() {
        for sessionID in [
            "osc7501:0AA440BB-6C48-4C8E-83C4-0033446D10BE",
            "live-surface:0AA440BB-6C48-4C8E-83C4-0033446D10BE",
            "live:0AA440BB-6C48-4C8E-83C4-0033446D10BE",
            "codexapp:thread-123",
        ] {
            #expect(TerminalRestoredAgentSession(
                agentID: "agy", sessionID: sessionID, title: "Task") == nil)
        }
    }

    @Test func resumeIsOnlyAvailableForAnIdleLiveShell() throws {
        let session = try #require(TerminalRestoredAgentSession(
            agentID: "codex", sessionID: "saved-session", title: "Task"))
        #expect(session.commandIfIdle(processExited: false, isWaitingForInput: true) == session.command)
        #expect(session.commandIfIdle(processExited: false, isWaitingForInput: false) == nil)
        #expect(session.commandIfIdle(processExited: true, isWaitingForInput: true) == nil)
        #expect(session.commandIfIdle(processExited: true, isWaitingForInput: false) == nil)
    }

    @Test func snapshotDecodeDeduplicatesRepeatedLaunchArguments() throws {
        let polluted = Array(repeating: ["--mode", "accept-edits"], count: 20).flatMap { $0 }
        let payload = try makePayload(root: ["view": [
            "uuid": UUID().uuidString,
            "pwd": "/tmp/proj",
            "resumeAgentID": "agy",
            "resumeSessionID": "bf592639-54a0-4071-9f3f-02b9f5bc6499",
            "resumeLaunchArguments": polluted,
            "resumePermissionMode": "acceptEdits",
        ]])
        let snap = try #require(PreparedTerminalTabRestoration(payload: payload).surfaces.first)
        #expect(snap.resumeLaunchArguments == ["--mode", "accept-edits"])

        let restored = try #require(TerminalRestoredAgentSession(
            agentID: snap.resumeAgentID,
            sessionID: snap.resumeSessionID,
            launchArguments: snap.resumeLaunchArguments,
            permissionMode: snap.resumePermissionMode
        ))
        #expect(restored.command == "agy --resume bf592639-54a0-4071-9f3f-02b9f5bc6499 --mode accept-edits")
    }

    @Test func controlPQuickRecallInsertsResumeOnceThenHandsOffToShellHistory() {
        var recall = RestoredResumeQuickRecall()
        let resumeCommand = "agy --resume bf592639-54a0-4071-9f3f-02b9f5bc6499 --mode accept-edits"
        recall.arm(command: resumeCommand)
        #expect(recall.isArmed)
        #expect(!recall.isStagedInPrompt)

        // 1st ^P at an empty prompt inserts the resume command and stages the hint.
        let first = recall.handle(
            intent: .controlP,
            isAtEmptyPrompt: true,
            isWaitingForInput: true,
            isShellForeground: true,
            hasExecutedCommand: false
        )
        #expect(first == .insertResumeCommand(resumeCommand))
        #expect(recall.isStagedInPrompt)

        // ^N right after 1st ^P clears the staged command and re-arms at empty prompt.
        let stepForward = recall.handle(
            intent: .controlN,
            isAtEmptyPrompt: false,
            isWaitingForInput: true,
            isShellForeground: true,
            hasExecutedCommand: false
        )
        #expect(stepForward == .clearOnly)
        #expect(recall.isArmed)
        #expect(!recall.isStagedInPrompt)

        // Pressing ^P again inserts the resume command once more.
        let reinsert = recall.handle(
            intent: .controlP,
            isAtEmptyPrompt: true,
            isWaitingForInput: true,
            isShellForeground: true,
            hasExecutedCommand: false
        )
        #expect(reinsert == .insertResumeCommand(resumeCommand))
        #expect(recall.isStagedInPrompt)

        // 2nd consecutive ^P clears the resume command and lets ^P reach the shell for last command.
        let second = recall.handle(
            intent: .controlP,
            isAtEmptyPrompt: false,
            isWaitingForInput: true,
            isShellForeground: true,
            hasExecutedCommand: false
        )
        #expect(second == .clearAndPassThrough)
        #expect(recall.phase == .disarmed)
        #expect(!recall.isStagedInPrompt)

        // Subsequent ^P and ^N always pass directly through to the shell.
        let third = recall.handle(
            intent: .controlP,
            isAtEmptyPrompt: false,
            isWaitingForInput: true,
            isShellForeground: true,
            hasExecutedCommand: false
        )
        #expect(third == .passThrough)
        #expect(recall.phase == .disarmed)
    }

    @Test func controlPQuickRecallRespectsTypedPrefixExecutedCommandsAndKeyIntents() {
        var recall = RestoredResumeQuickRecall()
        recall.arm(command: "claude --resume sid-1")

        // When prompt is non-empty (user typed a prefix), ^P passes through to shell prefix search.
        let withPrefix = recall.handle(
            intent: .controlP,
            isAtEmptyPrompt: false,
            isWaitingForInput: true,
            isShellForeground: true,
            hasExecutedCommand: false
        )
        #expect(withPrefix == .passThrough)
        #expect(recall.isArmed)

        // Once a real command has executed in the shell, quick-recall disarms permanently.
        let afterCommand = recall.handle(
            intent: .controlP,
            isAtEmptyPrompt: true,
            isWaitingForInput: true,
            isShellForeground: true,
            hasExecutedCommand: true
        )
        #expect(afterCommand == .passThrough)
        #expect(recall.phase == .disarmed)

        // Key intent parsing handles ^P, ^N, Enter, IME keyCode fallback, and ignores Cmd chords.
        #expect(RestoredResumeQuickRecall.KeyIntent.from(
            modifiers: .control, charactersIgnoringModifiers: "p", keyCode: 35
        ) == .controlP)
        #expect(RestoredResumeQuickRecall.KeyIntent.from(
            modifiers: .control, charactersIgnoringModifiers: "π", keyCode: 35
        ) == .controlP)
        #expect(RestoredResumeQuickRecall.KeyIntent.from(
            modifiers: .control, charactersIgnoringModifiers: "n", keyCode: 45
        ) == .controlN)
        #expect(RestoredResumeQuickRecall.KeyIntent.from(
            modifiers: .command, charactersIgnoringModifiers: "c", keyCode: 8
        ) == nil)
        #expect(RestoredResumeQuickRecall.KeyIntent.from(
            modifiers: [], charactersIgnoringModifiers: "\r", keyCode: 36
        ) == .submitOrInterrupt)
    }

    @Test func clearingLiveRunningAgentFlagsStripsOnlyRunningFlagAcrossSplits() throws {
        let left = UUID().uuidString
        let right = UUID().uuidString
        let payload = try makePayload(root: ["split": [
            "direction": ["vertical": [:]], "ratio": 0.5,
            "left": ["view": [
                "uuid": left, "pwd": "/left",
                "resumeAgentID": "claude", "resumeSessionID": "sid-left",
                "wasAgentRunningAtSave": true,
                "resumePermissionMode": "fullAccess"
            ]],
            "right": ["view": [
                "uuid": right, "pwd": "/right",
                "resumeAgentID": "codex", "resumeSessionID": "sid-right",
                "wasAgentRunningAtSave": true
            ]]
        ]])
        let state = try JSONDecoder().decode(
            SessionPersistence.PersistedTabState.self,
            from: try JSONEncoder().encode(payload)
        )
        #expect(state.hasLiveRunningAgent)

        let stripped = state.clearingLiveRunningAgentFlags()
        #expect(!stripped.hasLiveRunningAgent)

        let strippedPayload = try #require(stripped.deferredPayload)
        let prepared = try PreparedTerminalTabRestoration(payload: strippedPayload)
        #expect(prepared.surfaces.count == 2)
        #expect(!prepared.surfaces[0].wasAgentRunningAtSave)
        #expect(prepared.surfaces[0].resumeAgentID == "claude")
        #expect(prepared.surfaces[0].resumeSessionID == "sid-left")
        #expect(prepared.surfaces[0].resumePermissionMode == "fullAccess")
        #expect(!prepared.surfaces[1].wasAgentRunningAtSave)
        #expect(prepared.surfaces[1].resumeAgentID == "codex")
        #expect(prepared.surfaces[1].resumeSessionID == "sid-right")
        #expect(strippedPayload.objectValue?["futureField"]?.stringValue == "kept")
    }

    @Test func autoResumeRequiresExplicitAllowAutoResumePermission() {
        #expect(Ghostty.SurfaceView.shouldAutoResumeRestoredAgent(
            hasRestoredSession: true,
            wasAgentRunningAtSave: true,
            allowAutoResume: true,
            isAutoResumeSettingEnabled: true,
            allowAutoContinue: true
        ))
        #expect(!Ghostty.SurfaceView.shouldAutoResumeRestoredAgent(
            hasRestoredSession: true,
            wasAgentRunningAtSave: true,
            allowAutoResume: false,
            isAutoResumeSettingEnabled: true,
            allowAutoContinue: true
        ))
        #expect(!Ghostty.SurfaceView.shouldAutoResumeRestoredAgent(
            hasRestoredSession: true,
            wasAgentRunningAtSave: false,
            allowAutoResume: true,
            isAutoResumeSettingEnabled: true,
            allowAutoContinue: true
        ))
    }

    @MainActor
    @Test func appendTabbedWindowsInOrderPreservesExactTabOrder() throws {
        let titles = ["Tab-A", "Tab-B", "Tab-C", "Tab-D", "Tab-E"]
        let windows: [NSWindow] = titles.map { title in
            let window = NSWindow(
                contentRect: NSRect(x: 100, y: 100, width: 320, height: 220),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = title
            window.tabbingMode = .preferred
            window.isReleasedWhenClosed = false
            return window
        }
        defer {
            for window in windows {
                window.orderOut(nil)
                window.close()
            }
        }

        let baseWindow = try #require(windows.first)
        let previousTabbingMode = baseWindow.tabbingMode
        baseWindow.tabbingMode = .disallowed
        baseWindow.orderFront(nil)
        baseWindow.tabbingMode = previousTabbingMode

        let result = baseWindow.appendTabbedWindowsInOrder(Array(windows.dropFirst()))
        #expect(result.failed.isEmpty)
        #expect(result.attached.count == titles.count - 1)
        let restoredTitles = try #require(baseWindow.tabGroup?.windows.map(\.title))
        #expect(restoredTitles == titles)
    }

    private func makePayload(root: [String: Any]) throws -> SessionPersistence.JSONValue {
        let data = try JSONSerialization.data(withJSONObject: [
            "surfaceTree": ["version": 1, "root": root], "futureField": "kept"
        ])
        return try JSONDecoder().decode(SessionPersistence.JSONValue.self, from: data)
    }
}
