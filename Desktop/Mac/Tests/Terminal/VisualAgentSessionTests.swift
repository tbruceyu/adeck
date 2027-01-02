import AdeckHUD
import AppKit
import Foundation
import GhosttyKit
import Testing
@testable import Adeck

@Suite("VisualAgentSession")
struct VisualAgentSessionTests {
    // MARK: - Close & Reveal Natural Policy

    @Test("Creation canvas hides Terminal button and closes tab directly")
    func creationCanvasClosePolicy() {
        let draft = VisualAgentCreationDraft(
            workingDirectory: "/tmp/project",
            selectedAgentID: ALAgentCatalog.claude.id
        )
        let presentation: TerminalVisualAgentPresentation = .creating(draft)

        #expect(!VisualAgentClosePolicy.showsTerminalButton(for: presentation))
        #expect(
            VisualAgentClosePolicy.headerCloseDisposition(
                for: presentation,
                hasRevealedTerminalCanvas: false
            ) == .closeTab
        )
        #expect(
            VisualAgentClosePolicy.headerCloseDisposition(
                for: presentation,
                hasRevealedTerminalCanvas: true
            ) == .closeTab
        )
        #expect(
            !VisualAgentClosePolicy.allowsEscapeToReturnToTerminal(
                for: presentation,
                hasRevealedTerminalCanvas: true
            )
        )
    }

    @Test("Live visual session whose terminal was never revealed closes entire tab on × and blocks Esc reveal")
    func liveVisualSessionNeverRevealedTerminalPolicy() {
        let source = AgentSessionRecord.source(forSessionSource: "claude")
        let record = AgentSessionRecord.pendingLiveSurface(source: source, surfaceID: "surf-1")
        let presentation: TerminalVisualAgentPresentation = .session(
            VisualAgentSessionBinding(record: record, workingDirectory: "/tmp/project")
        )

        #expect(VisualAgentClosePolicy.showsTerminalButton(for: presentation))
        #expect(
            VisualAgentClosePolicy.headerCloseDisposition(
                for: presentation,
                hasRevealedTerminalCanvas: false
            ) == .closeTab
        )
        #expect(
            !VisualAgentClosePolicy.allowsEscapeToReturnToTerminal(
                for: presentation,
                hasRevealedTerminalCanvas: false
            )
        )
    }

    @Test("Live visual session whose terminal was previously revealed returns to terminal on × and Esc")
    func liveVisualSessionAfterTerminalRevealPolicy() {
        let source = AgentSessionRecord.source(forSessionSource: "codex")
        let record = AgentSessionRecord.pendingLiveSurface(source: source, surfaceID: "surf-2")
        let presentation: TerminalVisualAgentPresentation = .session(
            VisualAgentSessionBinding(record: record, workingDirectory: "/tmp/project")
        )

        #expect(VisualAgentClosePolicy.showsTerminalButton(for: presentation))
        #expect(
            VisualAgentClosePolicy.headerCloseDisposition(
                for: presentation,
                hasRevealedTerminalCanvas: true
            ) == .returnToTerminal
        )
        #expect(
            VisualAgentClosePolicy.allowsEscapeToReturnToTerminal(
                for: presentation,
                hasRevealedTerminalCanvas: true
            )
        )
    }

    @Test("Streaming output session hides Terminal button, forbids Esc/terminal switch, and closes tab directly")
    func streamingSessionCloseAndTerminalLockPolicy() {
        let binding = VisualAgentStreamingSessionBinding(
            sessionID: "visual-stream-test-1",
            agentID: ALAgentCatalog.claude.id,
            sourceID: "claude",
            displayName: "Claude Code",
            workingDirectory: "/tmp/project",
            initialPrompt: "Hello streaming"
        )
        let presentation: TerminalVisualAgentPresentation = .streamingSession(binding)

        #expect(presentation.isStreamingSession)
        #expect(!presentation.allowsSwitchingToTerminal)
        #expect(!VisualAgentClosePolicy.showsTerminalButton(for: presentation))
        #expect(
            VisualAgentClosePolicy.headerCloseDisposition(
                for: presentation,
                hasRevealedTerminalCanvas: false
            ) == .closeTab
        )
        #expect(
            VisualAgentClosePolicy.headerCloseDisposition(
                for: presentation,
                hasRevealedTerminalCanvas: true
            ) == .closeTab
        )
        #expect(
            !VisualAgentClosePolicy.allowsEscapeToReturnToTerminal(
                for: presentation,
                hasRevealedTerminalCanvas: true
            )
        )
    }

    @Test("Streaming output preference defaults to false and persists user selection")
    func streamingOutputPreferenceDefaultsFalseAndPersists() {
        let suiteName = "VisualAgentSessionTests.streaming.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(!VisualAgentPreferences.preferredStreamingOutputEnabled(defaults: defaults))

        VisualAgentPreferences.recordStreamingOutputEnabled(true, defaults: defaults)
        #expect(VisualAgentPreferences.preferredStreamingOutputEnabled(defaults: defaults))

        VisualAgentPreferences.recordStreamingOutputEnabled(false, defaults: defaults)
        #expect(!VisualAgentPreferences.preferredStreamingOutputEnabled(defaults: defaults))

        let defaultDraft = VisualAgentCreationDraft(
            workingDirectory: "/tmp/project",
            selectedAgentID: ALAgentCatalog.claude.id
        )
        #expect(!defaultDraft.streamingOutputEnabled)
    }

    // MARK: - Launch Command Builder Across All 7 Primary Agents

    @Test("Builds valid interactive launch commands across all 7 primary agents")
    func buildsInteractiveCommandsForAllPrimaryAgents() {
        let workspace = "/tmp/my workspace"

        let claude = VisualAgentLaunchCommandBuilder.buildCommand(
            agent: ALAgentCatalog.claude,
            executableToken: "claude",
            workingDirectory: workspace,
            modelID: "sonnet",
            reasoningEffort: .high,
            permissionMode: .acceptEdits
        )
        #expect(claude.command.contains("claude"))
        #expect(claude.command.contains("--permission-mode"))
        #expect(claude.command.contains("acceptEdits"))
        #expect(claude.command.contains("--model"))
        #expect(claude.command.contains("sonnet"))
        #expect(claude.command.contains("--effort"))
        #expect(claude.command.contains("high"))
        #expect(claude.permissionHint == "acceptEdits")

        let codex = VisualAgentLaunchCommandBuilder.buildCommand(
            agent: ALAgentCatalog.codex,
            executableToken: "codex",
            workingDirectory: workspace,
            modelID: "gpt-5.4",
            reasoningEffort: .xhigh,
            permissionMode: .fullAccess
        )
        #expect(codex.command.contains("codex"))
        #expect(codex.command.contains("--dangerously-bypass-approvals-and-sandbox"))
        #expect(codex.command.contains("--model"))
        #expect(codex.command.contains("model_reasoning_effort=\"xhigh\""))
        #expect(codex.permissionHint == "bypassPermissions")

        let trae = VisualAgentLaunchCommandBuilder.buildCommand(
            agent: ALAgentCatalog.traeCli,
            executableToken: "traex",
            workingDirectory: workspace,
            modelID: "Seed-2.1-Pro",
            reasoningEffort: .medium,
            permissionMode: .plan
        )
        #expect(trae.command.contains("traex"))
        #expect(trae.command.contains("--sandbox"))
        #expect(trae.command.contains("read-only"))
        #expect(trae.command.contains("--cd"))
        #expect(trae.command.contains("model_reasoning_effort=\"medium\""))

        let cursor = VisualAgentLaunchCommandBuilder.buildCommand(
            agent: ALAgentCatalog.cursor,
            executableToken: "cursor-agent",
            workingDirectory: workspace,
            modelID: "gpt-5.2",
            reasoningEffort: .high,
            permissionMode: .defaultMode
        )
        #expect(cursor.command.contains("cursor-agent"))
        #expect(cursor.command.contains("--trust"))
        #expect(cursor.command.contains("gpt-5.2[effort=high]"))
        #expect(cursor.permissionHint == nil)

        let agy = VisualAgentLaunchCommandBuilder.buildCommand(
            agent: ALAgentCatalog.agy,
            executableToken: "agy",
            workingDirectory: workspace,
            modelID: "gemini-4-neon-high",
            reasoningEffort: .max,
            permissionMode: .acceptEdits
        )
        #expect(agy.command.contains("agy"))
        #expect(agy.command.contains("--mode"))
        #expect(agy.command.contains("accept-edits"))
        #expect(agy.command.contains("--model"))
        #expect(agy.command.contains("gemini-4-neon"))
        #expect(!agy.command.contains("gemini-4-neon-high"))
        #expect(agy.command.contains("--effort"))
        #expect(agy.command.contains("max"))

        let gemini = VisualAgentLaunchCommandBuilder.buildCommand(
            agent: ALAgentCatalog.gemini,
            executableToken: "gemini",
            workingDirectory: workspace,
            modelID: "gemini-2.5-pro",
            reasoningEffort: .high, // Unsupported for Gemini; must be silently omitted.
            permissionMode: .fullAccess
        )
        #expect(gemini.command.contains("gemini"))
        #expect(gemini.command.contains("--approval-mode"))
        #expect(gemini.command.contains("yolo"))
        #expect(gemini.command.contains("-m"))
        #expect(gemini.command.contains("gemini-2.5-pro"))
        #expect(!gemini.command.contains("--effort"))

        let opencode = VisualAgentLaunchCommandBuilder.buildCommand(
            agent: ALAgentCatalog.openCode,
            executableToken: "opencode",
            workingDirectory: workspace,
            modelID: "anthropic/claude-sonnet-4",
            reasoningEffort: nil,
            permissionMode: .plan
        )
        #expect(opencode.command.contains("opencode"))
        #expect(opencode.command.contains("--agent"))
        #expect(opencode.command.contains("plan"))
        #expect(opencode.command.contains("--model"))
    }

    @Test("Default permission mode omits override flags and quotes paths containing spaces")
    func defaultModeAndBinaryQuoting() {
        let built = VisualAgentLaunchCommandBuilder.buildCommand(
            agent: ALAgentCatalog.claude,
            executableToken: "/Applications/My Tools/claude",
            workingDirectory: "/tmp/repo",
            modelID: "default",
            reasoningEffort: nil,
            permissionMode: .defaultMode
        )
        #expect(built.permissionHint == nil)
        #expect(built.command.hasPrefix("'/Applications/My Tools/claude'"))
        #expect(!built.command.contains("--model"))
        #expect(!built.command.contains("--permission-mode"))
        #expect(!built.command.contains("--dangerously-skip-permissions"))
    }

    // MARK: - Preferences Normalization

    @Test("Normalizes agent IDs across launcher kinds and hook aliases")
    func normalizesAgentPreferences() throws {
        let suiteName = "VisualAgentSessionTests.Prefs.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(VisualAgentPreferences.catalogAgent(forAnyID: "traecli")?.id == ALAgentCatalog.traeCli.id)
        #expect(VisualAgentPreferences.catalogAgent(forAnyID: "google-antigravity")?.id == ALAgentCatalog.agy.id)
        #expect(VisualAgentPreferences.catalogAgent(forAnyID: "opencode")?.id == ALAgentCatalog.openCode.id)
        #expect(VisualAgentPreferences.canonicalSource(for: ALAgentCatalog.traeCli).id == "traecli")
        #expect(VisualAgentPreferences.canonicalSource(for: ALAgentCatalog.openCode).id == "opencode")

        VisualAgentPreferences.recordSelectedAgentID("traecli", defaults: defaults)
        let preferred = VisualAgentPreferences.preferredAgentID(
            explicit: nil,
            installed: [ALAgentCatalog.claude, ALAgentCatalog.traeCli],
            defaults: defaults
        )
        #expect(preferred == ALAgentCatalog.traeCli.id)
    }

    // MARK: - Prompt-Aware Boot & First-Prompt Delivery Scheduler

    @Test("Injects launch command with history suppression and delivers initial prompt once agent TUI is ready")
    @MainActor
    func schedulerInjectsLaunchAndInitialPrompt() async throws {
        let scheduler = VisualAgentLaunchScheduler(
            pollInterval: 0.01,
            shellPromptTimeout: 0.5,
            agentReadyTimeout: 0.8,
            postTextEnterDelay: 0.01,
            tuiSettleDelay: 0.01
        )

        var shellReady = false
        var agentForeground = false
        var viewport = ""
        var sentTexts: [String] = []
        var suppressed: [String] = []
        var enterCount = 0
        var readyCalled = false
        var promptSentCalled = false

        let hooks = VisualAgentLaunchScheduler.Hooks(
            isSurfaceAlive: { true },
            isAtEmptyPrompt: { shellReady },
            isWaitingForInput: { false },
            foregroundExecutableName: { agentForeground ? "claude" : "zsh" },
            isExpectedAgentForeground: { agentForeground },
            visibleViewportText: { viewport },
            suppressNextCommandHistory: { suppressed.append($0) },
            sendText: { sentTexts.append($0) },
            sendEnter: { enterCount += 1 },
            onCommandInjected: {
                agentForeground = true
                viewport = "Claude Code v2.1\n> "
            },
            onAgentReady: { readyCalled = true },
            onInitialPromptSent: { promptSentCalled = true }
        )

        scheduler.start(
            command: "claude --model sonnet",
            initialPrompt: "Explain the architecture",
            hooks: hooks
        )
        #expect(scheduler.state == .waitingForShellPrompt)

        shellReady = true
        for _ in 0..<100 where scheduler.state != .completed {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(scheduler.state == .completed)
        #expect(suppressed == ["claude --model sonnet"])
        #expect(sentTexts == [" claude --model sonnet", "Explain the architecture"])
        #expect(enterCount == 2)
        #expect(readyCalled)
        #expect(promptSentCalled)
    }

    @Test("Skips auto-delivering initial prompt when an interactive confirmation prompt is blocking the TUI")
    @MainActor
    func schedulerDoesNotInjectPromptIntoBlockingDialog() async throws {
        let scheduler = VisualAgentLaunchScheduler(
            pollInterval: 0.01,
            shellPromptTimeout: 0.5,
            agentReadyTimeout: 0.5,
            postTextEnterDelay: 0.01,
            tuiSettleDelay: 0.01
        )

        var sentTexts: [String] = []
        var promptSentCalled = false
        var promptSkippedCalled = false

        let hooks = VisualAgentLaunchScheduler.Hooks(
            isSurfaceAlive: { true },
            isAtEmptyPrompt: { true },
            isWaitingForInput: { true },
            foregroundExecutableName: { "claude" },
            isExpectedAgentForeground: { true },
            visibleViewportText: {
                """
                Do you trust the files in this folder?
                ❯ 1. Yes, proceed
                  2. No, exit
                Enter to confirm · Esc to cancel
                """
            },
            sendText: { sentTexts.append($0) },
            sendEnter: {},
            onInitialPromptSent: { promptSentCalled = true },
            onInitialPromptSkipped: { promptSkippedCalled = true }
        )

        scheduler.start(
            command: "claude",
            initialPrompt: "Run tests",
            hooks: hooks
        )
        for _ in 0..<100 where scheduler.state != .completed {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(scheduler.state == .completed)
        #expect(sentTexts == [" claude"])
        #expect(!promptSentCalled)
        #expect(promptSkippedCalled)
    }

    @Test("Reports initial prompt skipped when agent never reaches foreground before timeout")
    @MainActor
    func schedulerReportsSkippedWhenForegroundTimesOut() async throws {
        let scheduler = VisualAgentLaunchScheduler(
            pollInterval: 0.01,
            shellPromptTimeout: 0.08,
            agentReadyTimeout: 0.2,
            postTextEnterDelay: 0.01,
            tuiSettleDelay: 0.01
        )

        var readyCalled = false
        var promptSentCalled = false
        var promptSkippedCalled = false

        let hooks = VisualAgentLaunchScheduler.Hooks(
            isSurfaceAlive: { true },
            isAtEmptyPrompt: { true },
            isWaitingForInput: { true },
            foregroundExecutableName: { "zsh" },
            isExpectedAgentForeground: { false },
            visibleViewportText: { "" },
            sendText: { _ in },
            sendEnter: {},
            onAgentReady: { readyCalled = true },
            onInitialPromptSent: { promptSentCalled = true },
            onInitialPromptSkipped: { promptSkippedCalled = true }
        )

        scheduler.start(
            command: "claude",
            initialPrompt: "Hello",
            hooks: hooks
        )
        for _ in 0..<100 where scheduler.state != .completed {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(scheduler.state == .completed)
        #expect(readyCalled)
        #expect(!promptSentCalled)
        #expect(promptSkippedCalled)
    }

    @Test("Cancels cleanly before injection if tab closes while waiting for shell prompt")
    @MainActor
    func schedulerCancelsCleanly() async throws {
        let scheduler = VisualAgentLaunchScheduler(
            pollInterval: 0.02,
            shellPromptTimeout: 0.5,
            agentReadyTimeout: 0.5,
            postTextEnterDelay: 0.01,
            tuiSettleDelay: 0.01
        )

        var sentTexts: [String] = []
        let hooks = VisualAgentLaunchScheduler.Hooks(
            isSurfaceAlive: { true },
            isAtEmptyPrompt: { false },
            isWaitingForInput: { false },
            foregroundExecutableName: { "zsh" },
            isExpectedAgentForeground: { false },
            visibleViewportText: { "" },
            sendText: { sentTexts.append($0) },
            sendEnter: {}
        )

        scheduler.start(command: "codex", initialPrompt: nil, hooks: hooks)
        scheduler.cancel()
        try await Task.sleep(nanoseconds: 50_000_000)

        #expect(scheduler.state == .cancelled)
        #expect(sentTexts.isEmpty)
    }

    // MARK: - Live TerminalController & TerminalWorkspaceHostView Integration

    @Test("Visual Agent mode hides terminal canvas while keeping center frame sized and releases lazy hosting view on exit")
    @MainActor
    func workspaceHostTransitionsAndLazyLifecycle() throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let draft = VisualAgentCreationDraft(
            workingDirectory: "/tmp",
            selectedAgentID: ALAgentCatalog.claude.id
        )
        let controller = TerminalController(
            delegate.ghostty,
            withSurfaceTree: .init(),
            initialVisualAgentPresentation: .creating(draft)
        )
        let window = try #require(controller.window)
        window.isReleasedWhenClosed = false
        defer {
            controller.close()
        }

        window.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)
        let hostView = try #require(controller.workspaceHostView)
        hostView.layoutSubtreeIfNeeded()

        // 1. Creation canvas state: hidden terminal, no Terminal titlebar toggle, retained PTY frame.
        #expect(!controller.hasRevealedTerminalCanvas)
        #expect(controller.isTerminalCoveredByToolTab)
        #expect(controller.visualAgentTitlebarToggleMode == .hidden)
        #expect(hostView.isShowingVisualAgentCanvas)
        #expect(hostView.hasMountedVisualAgentHostingViewForTesting)
        #expect(!hostView.visualAgentSlot.isHidden)
        #expect(hostView.centerWorkspaceSlot.isHidden)
        #expect(hostView.visualAgentSlot.frame.width > 100)
        #expect(hostView.centerWorkspaceSlot.frame == hostView.visualAgentSlot.frame)

        // 2. Upgrade in-place to live visual session (terminal still never revealed).
        let source = AgentSessionRecord.source(forSessionSource: "claude")
        let record = AgentSessionRecord.pendingLiveSurface(source: source, surfaceID: "surf-live")
        controller.presentVisualAgentSession(
            record: record,
            workingDirectory: "/tmp",
            pendingInitialPrompt: "Hello",
            isBootstrapping: true
        )
        hostView.layoutSubtreeIfNeeded()

        controller.markVisualAgentInitialPromptSkipped()
        if case .session(let updated) = controller.visualAgentPresentation {
            #expect(!updated.isBootstrapping)
            #expect(updated.pendingInitialPrompt == nil)
            #expect(updated.initialPromptSkippedToken == 1)
        } else {
            Issue.record("Expected visual session presentation after skipped initial prompt")
        }

        #expect(!controller.hasRevealedTerminalCanvas)
        #expect(controller.visualAgentTitlebarToggleMode == .canSwitchToTerminal)
        #expect(
            VisualAgentClosePolicy.headerCloseDisposition(
                for: controller.visualAgentPresentation,
                hasRevealedTerminalCanvas: controller.hasRevealedTerminalCanvas
            ) == .closeTab
        )
        #expect(hostView.isShowingVisualAgentCanvas)
        #expect(hostView.centerWorkspaceSlot.isHidden)

        // 3. Explicitly reveal terminal canvas: tears down lazy visual hosting view & unhides terminal.
        controller.showTerminalCanvas()
        hostView.layoutSubtreeIfNeeded()

        #expect(controller.hasRevealedTerminalCanvas)
        #expect(controller.visualAgentPresentation == nil)
        #expect(!controller.isTerminalCoveredByToolTab)
        #expect(!hostView.isShowingVisualAgentCanvas)
        #expect(!hostView.hasMountedVisualAgentHostingViewForTesting)
        #expect(hostView.visualAgentSlot.isHidden)
        #expect(!hostView.centerWorkspaceSlot.isHidden)

        // 4. Re-enter visual session after terminal has been revealed: header × now returns to terminal.
        controller.presentVisualAgentSession(record: record, workingDirectory: "/tmp")
        hostView.layoutSubtreeIfNeeded()

        #expect(controller.hasRevealedTerminalCanvas)
        #expect(hostView.isShowingVisualAgentCanvas)
        #expect(hostView.hasMountedVisualAgentHostingViewForTesting)
        #expect(
            VisualAgentClosePolicy.headerCloseDisposition(
                for: controller.visualAgentPresentation,
                hasRevealedTerminalCanvas: controller.hasRevealedTerminalCanvas
            ) == .returnToTerminal
        )

        controller.handleVisualAgentHeaderClose()
        hostView.layoutSubtreeIfNeeded()
        #expect(controller.visualAgentPresentation == nil)
        #expect(!hostView.centerWorkspaceSlot.isHidden)
        #expect(!controller.isClosingWindow)
    }

    @Test("Opening or dismissing the session drawer never destroys the active Visual Agent canvas")
    @MainActor
    func drawerSyncPreservesActiveVisualAgentCanvas() throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let draft = VisualAgentCreationDraft(
            workingDirectory: "/tmp",
            selectedAgentID: "claude"
        )
        let controller = TerminalController(
            delegate.ghostty,
            withSurfaceTree: .init(),
            initialVisualAgentPresentation: .creating(draft)
        )
        let window = try #require(controller.window)
        window.isReleasedWhenClosed = false
        defer {
            controller.close()
        }

        window.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)
        let hostView = try #require(controller.workspaceHostView)
        hostView.layoutSubtreeIfNeeded()

        #expect(hostView.isShowingVisualAgentCanvas)
        #expect(hostView.hasMountedVisualAgentHostingViewForTesting)
        #expect(!hostView.visualAgentSlot.isHidden)

        // Clearing `agentSessionDrawer` (including nil -> nil or open -> nil)
        // must never tear down `visualAgentHostingView` and leave a blank canvas.
        controller.agentSessionDrawer = nil
        hostView.layoutSubtreeIfNeeded()
        #expect(hostView.isShowingVisualAgentCanvas)
        #expect(hostView.hasMountedVisualAgentHostingViewForTesting)
        #expect(!hostView.visualAgentSlot.isHidden)

        let source = AgentSessionRecord.source(forSessionSource: "claude")
        let record = AgentSessionRecord.pendingLiveSurface(source: source, surfaceID: "drawer-test")
        controller.agentSessionDrawer = AgentSessionDrawerPresentation(
            record: record,
            workingDirectory: "/tmp",
            initialSearchQuery: "",
            initialSearchOptions: AgentSessionSearchOptions()
        )
        hostView.layoutSubtreeIfNeeded()
        #expect(hostView.isShowingVisualAgentCanvas)
        #expect(hostView.hasMountedVisualAgentHostingViewForTesting)

        controller.agentSessionDrawer = nil
        hostView.layoutSubtreeIfNeeded()
        #expect(hostView.isShowingVisualAgentCanvas)
        #expect(hostView.hasMountedVisualAgentHostingViewForTesting)
        #expect(!hostView.visualAgentSlot.isHidden)
    }

    @Test("Visual Agent tab resigns hidden surface responder and stays navigable via Cmd+Shift+[/]")
    @MainActor
    func visualAgentTabResignsHiddenSurfaceAndCyclesTabs() throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let controllerA = TerminalController(delegate.ghostty)
        let controllerB = TerminalController(delegate.ghostty)
        let windowA = try #require(controllerA.window as? TerminalWindow)
        let windowB = try #require(controllerB.window as? TerminalWindow)
        windowA.isReleasedWhenClosed = false
        windowB.isReleasedWhenClosed = false
        defer {
            controllerB.close()
            controllerA.close()
        }

        windowA.setFrame(NSRect(x: 100, y: 100, width: 1000, height: 700), display: false)
        windowB.setFrame(NSRect(x: 100, y: 100, width: 1000, height: 700), display: false)
        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)

        let hostA = try #require(controllerA.workspaceHostView)
        let surfaceA = try #require(controllerA.surfaceTree.first)
        hostA.layoutSubtreeIfNeeded()

        // In normal terminal mode, a visible focused SurfaceView is treated as an active surface responder.
        _ = windowA.makeFirstResponder(surfaceA)
        #expect(windowA.firstResponder === surfaceA)
        #expect(windowA.hasActiveVisibleSurfaceResponder)

        // Switching Tab A into full-tab Visual Agent Mode must immediately resign
        // the hidden SurfaceView so Cmd+Shift+[/] is never swallowed by a hidden view.
        let source = AgentSessionRecord.source(forSessionSource: "claude")
        let record = AgentSessionRecord.pendingLiveSurface(source: source, surfaceID: surfaceA.id.uuidString)
        controllerA.presentVisualAgentSession(record: record, workingDirectory: "/tmp")
        hostA.layoutSubtreeIfNeeded()

        #expect(windowA.firstResponder !== surfaceA)
        #expect(!windowA.hasActiveVisibleSurfaceResponder)

        // Even if firstResponder transiently points back at the hidden SurfaceView,
        // TerminalWindow must treat it as non-surface because the terminal is covered.
        _ = windowA.makeFirstResponder(surfaceA)
        #expect(!windowA.hasActiveVisibleSurfaceResponder)

        // Both the Visual Agent tab and sibling tab must appear in visual tab order
        // and cycle cleanly via selectTab / selectNextTab / selectPreviousTab.
        let ordered = try #require(controllerA.tabsModel?.visualOrderedWindows())
        #expect(ordered.contains(where: { $0 === windowA }))
        #expect(ordered.contains(where: { $0 === windowB }))

        windowA.tabGroup?.selectedWindow = windowA
        #expect(controllerA.selectTab(tab: GHOSTTY_GOTO_TAB_NEXT, requireKeyWindow: false))
        #expect(windowA.tabGroup?.selectedWindow === windowB)

        // Also test performKeyEquivalent end-to-end when the window can become key
        // (including with a Chinese Pinyin IME Cmd+Shift+] event).
        windowA.makeKeyAndOrderFront(nil)
        if windowA.isKeyWindow {
            _ = windowA.makeFirstResponder(surfaceA)
            let chineseNext = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command, .shift],
                timestamp: 0,
                windowNumber: windowA.windowNumber,
                context: nil,
                characters: "」",
                charactersIgnoringModifiers: "」",
                isARepeat: false,
                keyCode: 30
            ))
            #expect(windowA.performKeyEquivalent(with: chineseNext))
            #expect(windowA.tabGroup?.selectedWindow === windowB)
        }
    }

    // MARK: - Agent-Session-Ranked Candidate Workspaces

    @Test("Ranks candidate workspaces by Agent session count descending and merges fallback directories without duplicates")
    func ranksCandidateDirectoriesByAgentSessionCount() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VisualAgentCandidates-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let alpha = root.appendingPathComponent("alpha", isDirectory: true)
        let beta = root.appendingPathComponent("beta", isDirectory: true)
        let gamma = root.appendingPathComponent("gamma", isDirectory: true)
        let current = root.appendingPathComponent("current-empty", isDirectory: true)
        let subproj = root.appendingPathComponent("subproj", isDirectory: true)
        let openOnly = root.appendingPathComponent("open-only", isDirectory: true)
        let recentOnly = root.appendingPathComponent("recent-only", isDirectory: true)
        for dir in [alpha, beta, gamma, current, subproj, openOnly, recentOnly] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        }
        let betaLink = root.appendingPathComponent("beta-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: betaLink, withDestinationURL: beta)

        let resolved = { (url: URL) in
            VisualAgentDirectoryCandidate.normalizedPath(url.standardizedFileURL.resolvingSymlinksInPath().path)
        }

        // Deliberately pass unsorted session counts + symlink duplicates + missing directory.
        let rankedHistory = [
            AgentCommonProjectDirectory(path: gamma.path, runCount: 4),
            AgentCommonProjectDirectory(path: alpha.path, runCount: 12),
            AgentCommonProjectDirectory(path: beta.path, runCount: 25),
            AgentCommonProjectDirectory(path: betaLink.path, runCount: 99),
            AgentCommonProjectDirectory(path: root.appendingPathComponent("missing").path, runCount: 50),
        ]

        let candidates = VisualAgentSessionLauncher.rankedCandidateDirectories(
            currentDirectory: current.path + "/",
            rankedAgentDirectories: rankedHistory,
            subProjectDirectories: [subproj.path, alpha.path],
            openTabDirectories: [betaLink.path, openOnly.path],
            recentDirectories: [gamma.path + "/", recentOnly.path]
        )

        #expect(candidates.map(\.path) == [
            resolved(beta),
            resolved(alpha),
            resolved(gamma),
            resolved(current),
            resolved(subproj),
            resolved(openOnly),
            resolved(recentOnly),
        ])
        #expect(candidates.map(\.sessionCount) == [25, 12, 4, 0, 0, 0, 0])
        #expect(candidates[0].isOpenTab == true) // beta matched via betaLink symlink
        #expect(candidates[1].isOpenTab == false)
        #expect(candidates[5].isOpenTab == true)
        // Ensure stored paths have no trailing slashes so active matching is exact.
        #expect(candidates.allSatisfy { !$0.path.hasSuffix("/") || $0.path == "/" })
    }

    @Test("Preserves tie-breaking order and keeps current directory reachable when exceeding limit")
    func preservesTieBreakingAndRetainsCurrentDirectoryUnderLimit() {
        let rankedHistory = [
            AgentCommonProjectDirectory(path: "/work/recent-tie", runCount: 5),
            AgentCommonProjectDirectory(path: "/work/older-tie", runCount: 5),
            AgentCommonProjectDirectory(path: "/work/top", runCount: 10),
        ]

        let candidates = VisualAgentSessionLauncher.rankedCandidateDirectories(
            currentDirectory: "/work/new-folder",
            rankedAgentDirectories: rankedHistory,
            limit: 3,
            resolvingSymlinks: false,
            directoryExists: { _ in true }
        )

        #expect(candidates.map(\.path) == [
            "/work/top",
            "/work/recent-tie",
            "/work/new-folder",
        ])
        #expect(candidates.map(\.sessionCount) == [10, 5, 0])
    }

    @Test("Disambiguates duplicate workspace folder names with parent context")
    func disambiguatesDuplicateCandidateLabels() {
        let candidates = [
            VisualAgentDirectoryCandidate(
                url: URL(fileURLWithPath: "/Users/me/Projects/adeck1", isDirectory: true),
                path: "/Users/me/Projects/adeck1",
                sessionCount: 40,
                isOpenTab: true
            ),
            VisualAgentDirectoryCandidate(
                url: URL(fileURLWithPath: "/Users/me/Work/app", isDirectory: true),
                path: "/Users/me/Work/app",
                sessionCount: 15,
                isOpenTab: false
            ),
            VisualAgentDirectoryCandidate(
                url: URL(fileURLWithPath: "/Users/me/Personal/app", isDirectory: true),
                path: "/Users/me/Personal/app",
                sessionCount: 8,
                isOpenTab: false
            ),
            VisualAgentDirectoryCandidate(
                url: URL(fileURLWithPath: "/Volumes/A/src/web", isDirectory: true),
                path: "/Volumes/A/src/web",
                sessionCount: 3,
                isOpenTab: false
            ),
            VisualAgentDirectoryCandidate(
                url: URL(fileURLWithPath: "/Volumes/B/src/web", isDirectory: true),
                path: "/Volumes/B/src/web",
                sessionCount: 2,
                isOpenTab: false
            ),
        ]

        let labels = VisualAgentDirectoryCandidate.disambiguatedLabels(for: candidates)

        #expect(labels["/Users/me/Projects/adeck1"] == "adeck1")
        #expect(labels["/Users/me/Work/app"] == "app · Work")
        #expect(labels["/Users/me/Personal/app"] == "app · Personal")
        #expect(labels["/Volumes/A/src/web"] == "web · A/src")
        #expect(labels["/Volumes/B/src/web"] == "web · B/src")
    }

    @Test("Normalizes paths without trailing slashes for consistent active workspace matching")
    func normalizesPathsWithoutTrailingSlash() {
        #expect(VisualAgentDirectoryCandidate.normalizedPath("/Users/me/repo/") == "/Users/me/repo")
        #expect(VisualAgentDirectoryCandidate.normalizedPath("/") == "/")
        #expect(
            VisualAgentDirectoryCandidate.canonicalKey(for: "/Users/me/Repo/", resolvingSymlinks: false)
                == VisualAgentDirectoryCandidate.canonicalKey(for: "/Users/me/repo", resolvingSymlinks: false)
        )
    }

    // MARK: - Shortcut Tooltip Formatter

    @Test("Formats action tooltips with wired shortcuts without duplication")
    func formatsShortcutTooltipsConsistently() {
        #expect(
            ShortcutTooltipFormatter.tooltip("View in Terminal", shortcut: "⇧⌘E")
                == "View in Terminal (⇧⌘E)"
        )
        #expect(
            ShortcutTooltipFormatter.tooltip("在终端中查看", shortcut: "⇧⌘E")
                == "在终端中查看 (⇧⌘E)"
        )
        #expect(
            ShortcutTooltipFormatter.tooltip("New Tab (⌘T)", shortcut: "⌘T")
                == "New Tab (⌘T)"
        )
        #expect(
            ShortcutTooltipFormatter.tooltip("Close Tab", shortcut: nil)
                == "Close Tab"
        )
        #expect(
            ShortcutTooltipFormatter.tooltip("Close Tab", shortcut: "  ")
                == "Close Tab"
        )
    }

    // MARK: - Login-Wrapped Direct-Launch Foreground Resolution

    @Test("Unwraps /usr/bin/login leader to the direct child Agent executable in the same process group")
    func unwrapsLoginWrapperForegroundExecutable() {
        let resolved = Ghostty.Surface.resolveForegroundExecutablePath(
            leaderPID: 16051,
            leaderExecutablePath: "/usr/bin/login",
            groupMembers: [
                (pid: 16051, ppid: 23421, executablePath: "/usr/bin/login"),
                (pid: 16052, ppid: 16051, executablePath: "/Users/dev/.local/bin/agy"),
                (pid: 16090, ppid: 16052, executablePath: "/usr/bin/git"),
            ]
        )
        #expect(resolved == "/Users/dev/.local/bin/agy")

        // Non-login leaders pass through directly without inspecting members.
        let shell = Ghostty.Surface.resolveForegroundExecutablePath(
            leaderPID: 25796,
            leaderExecutablePath: "/bin/zsh",
            groupMembers: [
                (pid: 25797, ppid: 25796, executablePath: "/Users/dev/.local/bin/agy"),
            ]
        )
        #expect(shell == "/bin/zsh")
    }

    @Test("Live foreground check recognizes login-wrapped Agent sessions via process group ID")
    @MainActor
    func liveForegroundSessionMatchesLoginWrappedAgentByPGID() {
        #expect(
            AgentSessionActions.isLiveForegroundSession(
                isRemote: false,
                hookSource: "google-antigravity",
                hookPID: 16052,
                hookPGID: 16051,
                foregroundPID: 16051,
                foregroundExecutablePath: "/Users/dev/.local/bin/agy"
            )
        )
        #expect(
            AgentSessionActions.isLiveForegroundSession(
                isRemote: false,
                hookSource: "google-antigravity",
                hookPID: 16052,
                hookPGID: 16051,
                foregroundPID: 16051,
                foregroundExecutablePath: "/usr/bin/login"
            )
        )
        // Exiting back to an interactive shell must report ended.
        #expect(
            !AgentSessionActions.isLiveForegroundSession(
                isRemote: false,
                hookSource: "google-antigravity",
                hookPID: 16052,
                hookPGID: 16051,
                foregroundPID: 25796,
                foregroundExecutablePath: "/bin/zsh"
            )
        )
    }

    // MARK: - Experimental Split-Pane Visual Agent Policy

    @Test("Split-pane Visual Agent routing requires experimental opt-in and split tree or active pane session")
    @MainActor
    func splitPaneVisualAgentRoutingAndOcclusionPolicies() {
        // Off by default: never routes into a split pane even when split.
        #expect(!BaseTerminalController.shouldPresentVisualSessionInSplitPane(
            experimentalEnabled: false,
            isSplitTree: true,
            hasExistingPaneSession: false
        ))
        #expect(!BaseTerminalController.shouldPresentVisualSessionInSplitPane(
            experimentalEnabled: false,
            isSplitTree: true,
            hasExistingPaneSession: true
        ))

        // Enabled: single-pane tabs stay full-tab unless already hosting a pane session.
        #expect(!BaseTerminalController.shouldPresentVisualSessionInSplitPane(
            experimentalEnabled: true,
            isSplitTree: false,
            hasExistingPaneSession: false
        ))
        #expect(BaseTerminalController.shouldPresentVisualSessionInSplitPane(
            experimentalEnabled: true,
            isSplitTree: false,
            hasExistingPaneSession: true
        ))
        #expect(BaseTerminalController.shouldPresentVisualSessionInSplitPane(
            experimentalEnabled: true,
            isSplitTree: true,
            hasExistingPaneSession: false
        ))

        // Per-leaf occlusion pauses only covered panes while sibling panes stay live.
        #expect(BaseTerminalController.shouldRenderLeafSurface(treeVisible: true, isPaneCoveredByVisualAgent: false))
        #expect(!BaseTerminalController.shouldRenderLeafSurface(treeVisible: true, isPaneCoveredByVisualAgent: true))
        #expect(!BaseTerminalController.shouldRenderLeafSurface(treeVisible: false, isPaneCoveredByVisualAgent: false))
    }

    @Test("Experimental split-pane Visual Agent setting defaults to false and persists cleanly")
    @MainActor
    func experimentalSplitPaneSettingDefaultsOffAndPersists() {
        let suite = "VisualAgentSessionTests.splitPane.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(!ExperimentalFeaturesSettings.isSplitPaneVisualAgentEnabled(defaults: defaults))
        let settings = ExperimentalFeaturesSettings(defaults: defaults)
        #expect(!settings.splitPaneVisualAgentEnabled)

        settings.splitPaneVisualAgentEnabled = true
        #expect(ExperimentalFeaturesSettings.isSplitPaneVisualAgentEnabled(defaults: defaults))

        settings.splitPaneVisualAgentEnabled = false
        #expect(!ExperimentalFeaturesSettings.isSplitPaneVisualAgentEnabled(defaults: defaults))
    }

    // MARK: - Conversation Reset (/clear, /new, /reset) & History Metadata Refresh

    @Test("Streaming Visual Agent /clear resets messages and CLI session binding in place")
    @MainActor
    func streamingVisualAgentClearResetsConversationInPlace() {
        let binding = VisualAgentStreamingSessionBinding(
            sessionID: "visual-stream-clear-test",
            agentID: ALAgentCatalog.agy.id,
            sourceID: "agy",
            displayName: "Antigravity",
            workingDirectory: "/tmp/project",
            cliSessionID: "conv-old-123",
            title: "Previous Task"
        )
        let controller = VisualAgentStreamingSessionController(binding: binding)
        controller.messages = [
            AdeckDaemonMessage(
                id: "m1",
                runID: nil,
                ordinal: 1,
                role: .user,
                content: "First question",
                status: .final,
                revision: 1,
                clientOperationID: nil,
                createdAt: "2027-01-01T14:00:00Z",
                updatedAt: "2027-01-01T14:00:00Z",
                activities: [],
                usage: nil
            ),
            AdeckDaemonMessage(
                id: "m2",
                runID: nil,
                ordinal: 2,
                role: .assistant,
                content: "First answer",
                status: .final,
                revision: 1,
                clientOperationID: nil,
                createdAt: "2027-01-01T14:00:05Z",
                updatedAt: "2027-01-01T14:00:05Z",
                activities: [],
                usage: nil
            ),
        ]
        #expect(!controller.turns.isEmpty)
        #expect(controller.cliSessionID == "conv-old-123")

        controller.sendPrompt("/clear")

        #expect(controller.messages.isEmpty)
        #expect(controller.turns.isEmpty)
        #expect(controller.cliSessionID == nil)
        #expect(controller.sessionTitle == nil)
        #expect(!controller.isRunning)

        #expect(!AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(trimmedText: "/clear", hasAttachments: false))
        #expect(!AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(trimmedText: "/new", hasAttachments: false))
        #expect(!AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(trimmedText: "/reset", hasAttachments: false))
    }

    @Test("History sidebar bumps metadata revision when live session swaps into history with unchanged count")
    @MainActor
    func historySidebarBumpsMetadataRevisionOnCountPreservingSwap() {
        let model = AgentHistorySidebarModel(searchRunner: { _, _, _, _ in nil })
        let source = AgentSessionRecord.source(forSessionSource: "agy")
        let oldSession = AgentSessionRecord(
            id: "conv-old",
            source: source,
            title: "Old task",
            transcriptPath: "/tmp/conv-old/transcript_full.jsonl",
            lastModified: Date(timeIntervalSince1970: 1_700_000_100),
            isRunning: false
        )
        let newSession = AgentSessionRecord(
            id: "conv-new",
            source: source,
            title: "New task",
            transcriptPath: "/tmp/conv-new/transcript_full.jsonl",
            lastModified: Date(timeIntervalSince1970: 1_700_000_200),
            isRunning: false
        )

        // Initially oldSession is live (excluded from history); history has 1 item (newSession).
        model.applyScannedSessions([oldSession, newSession], liveIDs: [oldSession.id])
        #expect(model.historySessions.map(\.id) == [newSession.id])
        let revBefore = model.historyMetadataRevision

        // After /clear + next prompt, newSession becomes live and oldSession drops into history;
        // historySessions.count stays 1, yet historyMetadataRevision MUST advance so previews/turns load.
        model.applyScannedSessions([oldSession, newSession], liveIDs: [newSession.id])
        #expect(model.historySessions.count == 1)
        #expect(model.historySessions.map(\.id) == [oldSession.id])
        #expect(model.historyMetadataRevision > revBefore)
    }
}
