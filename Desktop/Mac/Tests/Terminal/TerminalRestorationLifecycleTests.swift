import AppKit
import Combine
import Testing
import AdeckCore
import GhosttyKit
@testable import Adeck

private enum RestorationPlaceholderTestError: Error {
    case timedOut
}

@Suite(.serialized)
@MainActor
struct TerminalRestorationLifecycleTests {
    @Test func unchangedTabRebuildDoesNotPublishButTitleChangeDoes() throws {
        let controller = try makeController()
        defer { controller.close() }
        controller.configurePendingRestoration(try tabState(id: UUID()), cachedTitle: "Saved task")
        let window = try #require(controller.window)
        let model = try #require(controller.tabsModel)
        model.rebuild()
        #expect(model.tabs.count == 1)

        var updates = 0
        let subscription = model.$tabs.dropFirst().sink { _ in updates += 1 }
        defer { subscription.cancel() }
        model.rebuild()
        model.rebuild()
        #expect(updates == 0)

        window.title = "Renamed task"
        model.rebuild()
        #expect(updates == 1)
        #expect(model.tabs.first?.title == "Renamed task")
        model.rebuild()
        #expect(updates == 1)
    }

    @Test func emptyRestorationTreeKeepsWindowContentAlive() throws {
        let controller = try makeController()
        defer { controller.close() }
        let window = try #require(controller.window)
        #expect(!controller.isClosingWindow)
        #expect(controller.surfaceTree.isEmpty)
        #expect(window.contentView is TerminalViewContainer)
        #expect(controller.tabsModel != nil)
        controller.surfaceTree = .init()
        #expect(!controller.isClosingWindow)
        #expect(window.contentView is TerminalViewContainer)
        #expect(controller.tabsModel != nil)
    }

    @Test func surfaceVisibilityTreatsSelectedKeyOrVisibleTabGroupWindowAsVisibleDuringTabSwitch() {
        // Newly-selected key tab before WindowServer updates its occlusionState must still render.
        #expect(BaseTerminalController.shouldRenderSurfaces(
            isSelectedInTabGroup: true,
            isCoveredByOverlay: false,
            isMiniaturized: false,
            windowIsKey: true,
            windowOcclusionVisible: false,
            anyTabInGroupOcclusionVisible: false
        ))

        // Selected tab inside a visible tab group renders even if its own occlusionState lags.
        #expect(BaseTerminalController.shouldRenderSurfaces(
            isSelectedInTabGroup: true,
            isCoveredByOverlay: false,
            isMiniaturized: false,
            windowIsKey: false,
            windowOcclusionVisible: false,
            anyTabInGroupOcclusionVisible: true
        ))

        // Background (unselected) tab never renders even when sibling tab is visible.
        #expect(!BaseTerminalController.shouldRenderSurfaces(
            isSelectedInTabGroup: false,
            isCoveredByOverlay: false,
            isMiniaturized: false,
            windowIsKey: false,
            windowOcclusionVisible: false,
            anyTabInGroupOcclusionVisible: true
        ))

        // Covered by tool tab / AdeckDaemon graphical view stays occluded for
        // terminal surfaces, while window content (Bot / Visual Agent / Winc
        // tool tabs) remains visible so its Winc buffers still restore.
        #expect(!BaseTerminalController.shouldRenderSurfaces(
            isSelectedInTabGroup: true,
            isCoveredByOverlay: true,
            isMiniaturized: false,
            windowIsKey: true,
            windowOcclusionVisible: true,
            anyTabInGroupOcclusionVisible: true
        ))
        #expect(BaseTerminalController.shouldRenderWindowContent(
            isSelectedInTabGroup: true,
            isMiniaturized: false,
            windowIsKey: true,
            windowOcclusionVisible: false,
            anyTabInGroupOcclusionVisible: false
        ))
        #expect(BaseTerminalController.shouldRenderWindowContent(
            isSelectedInTabGroup: true,
            isMiniaturized: false,
            windowIsKey: false,
            windowOcclusionVisible: false,
            anyTabInGroupOcclusionVisible: true
        ))
        #expect(!BaseTerminalController.shouldRenderWindowContent(
            isSelectedInTabGroup: false,
            isMiniaturized: false,
            windowIsKey: false,
            windowOcclusionVisible: false,
            anyTabInGroupOcclusionVisible: true
        ))
        #expect(!BaseTerminalController.shouldRenderWindowContent(
            isSelectedInTabGroup: true,
            isMiniaturized: true,
            windowIsKey: true,
            windowOcclusionVisible: true,
            anyTabInGroupOcclusionVisible: true
        ))

        // Miniaturized or genuinely hidden behind another app stays occluded.
        #expect(!BaseTerminalController.shouldRenderSurfaces(
            isSelectedInTabGroup: true,
            isCoveredByOverlay: false,
            isMiniaturized: true,
            windowIsKey: true,
            windowOcclusionVisible: true,
            anyTabInGroupOcclusionVisible: true
        ))
        #expect(!BaseTerminalController.shouldRenderSurfaces(
            isSelectedInTabGroup: true,
            isCoveredByOverlay: false,
            isMiniaturized: false,
            windowIsKey: false,
            windowOcclusionVisible: false,
            anyTabInGroupOcclusionVisible: false
        ))
    }

    @Test func pendingTabsMaterializeOnceWithoutReplacingWindowContent() async throws {
        let selected = try makeController()
        let background = try makeController()
        defer { selected.close(); background.close() }
        let selectedID = UUID()
        let backgroundID = UUID()
        selected.configurePendingRestoration(try tabState(id: selectedID), cachedTitle: "Selected")
        background.configurePendingRestoration(try tabState(id: backgroundID), cachedTitle: "Background")
        let selectedContent = try #require(selected.window?.contentView)
        let backgroundContent = try #require(background.window?.contentView)
        selected.activatePendingRestorationIfNeeded()
        #expect(selected.surfaceTree.isEmpty)
        #expect(!selected.terminalIsRestoring)
        selected.enablePendingRestorationActivation()
        background.enablePendingRestorationActivation()
        selected.activatePendingRestorationIfNeeded()
        #expect(selected.terminalIsRestoring)
        #expect(selected.surfaceTree.isEmpty)
        try await finishRestoration(selected)
        #expect(!selected.isClosingWindow)
        #expect(!selected.terminalIsRestoring)
        #expect(!selected.hasDeferredSurfaces)
        #expect(selected.window?.contentView === selectedContent)
        #expect(selected.surfaceTree.first?.id == selectedID)
        #expect(background.surfaceTree.isEmpty)
        #expect(background.hasPersistableSession)
        #expect(!background.isClosingWindow)
        #expect(background.window?.contentView === backgroundContent)
        try await finishRestoration(background)
        let surface = try #require(background.surfaceTree.first)
        #expect(surface.id == backgroundID)
        #expect(background.window?.contentView === backgroundContent)
        #expect(background.tabsModel != nil)
        #expect(!background.isClosingWindow)
        background.activatePendingRestorationIfNeeded()
        background.restorationPlaceholderDidAppear()
        #expect(background.pendingRestorationTask == nil)
        #expect(background.surfaceTree.first === surface)
    }

    @Test func preparedSplitTreeReusesAlreadyCreatedSurface() async throws {
        let controller = try makeController()
        defer { controller.close() }
        let id = UUID()
        let state = try tabState(id: id)
        let payload = try #require(state.deferredPayload)
        let prepared = try await Task.detached { try PreparedTerminalTabRestoration(payload: payload) }.value
        let app = try #require(controller.ghostty.app)
        let snapshot = try #require(prepared.surfaces.first)
        let surface = Ghostty.SurfaceView(app, restoring: snapshot)
        let restored = try prepared.materialize(using: [snapshot.uuidString: surface])
        #expect(restored.surfaceTree.first === surface)
        #expect(restored.focusedSurface == id.uuidString)
    }

    @Test func savedAgentIdentitySurvivesReplayAndAutosaveWithoutMaterializingMenuTargets() throws {
        let controller = try makeController()
        defer { controller.close() }
        let id = UUID()
        let state = try JSONDecoder().decode(SessionPersistence.PersistedTabState.self, from: Data("""
        {
          "focusedSurface": "\(id.uuidString)",
          "surfaceTree": {
            "version": 1,
            "root": { "view": {
              "uuid": "\(id.uuidString)", "pwd": "/tmp", "title": "Saved agent task",
              "resumeAgentID": "codex", "resumeSessionID": "saved-session"
            } }
          }
        }
        """.utf8))
        controller.configurePendingRestoration(state, cachedTitle: "Saved agent task")
        #expect(AgentSessionActions.resumeLastSessionMenuItem(for: controller) == nil)
        #expect(controller.surfaceTree.isEmpty)
        #expect(controller.hasDeferredSurfaces)
        #expect(controller.pendingRestorationTask == nil)

        let prepared = try PreparedTerminalTabRestoration(payload: #require(state.deferredPayload))
        let snapshot = try #require(prepared.surfaces.first)
        let app = try #require(controller.ghostty.app)
        let surface = Ghostty.SurfaceView(app, restoring: snapshot)
        #expect(surface.restoredAgentSession?.sessionID == "saved-session")
        surface.sizeDidChange(CGSize(width: 700, height: 500))
        #expect(surface.restoredAgentSession?.command == "codex resume saved-session")

        let wasAutosaving = Ghostty.SurfaceView.isEncodingAutosave
        Ghostty.SurfaceView.isEncodingAutosave = true
        defer { Ghostty.SurfaceView.isEncodingAutosave = wasAutosaving }
        let saved = try JSONDecoder().decode(TerminalSurfaceRestorationSnapshot.self,
            from: JSONEncoder().encode(surface))
        #expect(saved.resumeAgentID == "codex")
        #expect(saved.resumeSessionID == "saved-session")
    }

    @Test func savedAgentSnapshotBackfillsMissingTerminalHintsByExactSurface() throws {
        let controller = try makeController()
        defer { controller.close() }
        let id = UUID()
        let state = try tabState(id: id)
        let prepared = try PreparedTerminalTabRestoration(payload: #require(state.deferredPayload))
        let snapshot = try #require(prepared.surfaces.first)
        let app = try #require(controller.ghostty.app)
        let surface = Ghostty.SurfaceView(app, restoring: snapshot)
        #expect(surface.restoredAgentSession == nil)

        let unrelated = try #require(RestoredAgentSession(
            surfaceId: UUID().uuidString, sessionId: "other-session", providerSessionId: nil,
            source: "claude", lastActivity: .distantPast))
        surface.restoreAgentSessionIfNeeded(from: unrelated)
        #expect(surface.restoredAgentSession == nil)

        let saved = try #require(RestoredAgentSession(
            surfaceId: id.uuidString, sessionId: "internal-key", providerSessionId: "provider-session",
            source: "claude", lastActivity: .distantPast))
        surface.restoreAgentSessionIfNeeded(from: saved)
        #expect(surface.restoredAgentSession?.sessionID == "provider-session")
        #expect(surface.restoredAgentSession?.command == "claude --resume provider-session")
        surface.sizeDidChange(CGSize(width: 700, height: 500))
        #expect(surface.restoredAgentSession?.sessionID == "provider-session")
        controller.surfaceTree = .init(view: surface)
        controller.focusedSurface = surface
        let terminal = try #require(surface.surface)
        let prompt = "\r\n\u{1B}]133;A\u{7}$ \u{1B}]133;B\u{7}"
        prompt.withCString { ghostty_surface_print(terminal, $0, UInt(prompt.utf8.count)) }
        let menuItem = try #require(AgentSessionActions.resumeLastSessionMenuItem(for: controller))
        #expect(menuItem.title == String(localized: "Resume Last Session"))
        #expect((menuItem.target as? TerminalController) === controller)
        #expect((menuItem.representedObject as? Ghostty.SurfaceView) === surface)
        #expect(controller.validateMenuItem(menuItem))
        let submenuItems = try #require(menuItem.submenu?.items)
        #expect(submenuItems.count == 3)
        #expect(submenuItems.map(\.title) == [
            String(localized: "Resume in Current Terminal"),
            String(localized: "Resume in New Terminal"),
            String(localized: "Visual Resume"),
        ])
        for subItem in submenuItems {
            #expect(controller.validateMenuItem(subItem))
        }

        let partialInput = "echo "
        partialInput.withCString { ghostty_surface_print(terminal, $0, UInt(partialInput.utf8.count)) }
        #expect(AgentSessionActions.resumeLastSessionMenuItem(for: controller) == nil)
        #expect(!controller.validateMenuItem(menuItem))
    }

    @Test func terminalSurfaceIdleDetectionAndCurrentTerminalCommandFormatting() {
        // Empty shell prompt is idle.
        #expect(AgentSessionActions.isTerminalSurfaceIdle(
            processExited: false,
            isShowingVisualAgent: false,
            isAtEmptyPrompt: true,
            isWaitingForInput: true,
            foregroundExecutablePath: "/bin/zsh",
            hasLiveAgentSession: false
        ))

        // Plain interactive shell without shell integration is idle.
        #expect(AgentSessionActions.isTerminalSurfaceIdle(
            processExited: false,
            isShowingVisualAgent: false,
            isAtEmptyPrompt: false,
            isWaitingForInput: false,
            foregroundExecutablePath: "/bin/zsh",
            hasLiveAgentSession: false
        ))

        // Shell with partial user input at prompt must NOT be treated as idle.
        #expect(!AgentSessionActions.isTerminalSurfaceIdle(
            processExited: false,
            isShowingVisualAgent: false,
            isAtEmptyPrompt: false,
            isWaitingForInput: true,
            foregroundExecutablePath: "/bin/zsh",
            hasLiveAgentSession: false
        ))

        // Running foreground non-shell tool, exited surface, visual canvas, or live agent is not idle.
        #expect(!AgentSessionActions.isTerminalSurfaceIdle(
            processExited: false,
            isShowingVisualAgent: false,
            isAtEmptyPrompt: false,
            isWaitingForInput: false,
            foregroundExecutablePath: "/usr/bin/vim",
            hasLiveAgentSession: false
        ))
        #expect(!AgentSessionActions.isTerminalSurfaceIdle(
            processExited: true,
            isShowingVisualAgent: false,
            isAtEmptyPrompt: true,
            isWaitingForInput: true,
            foregroundExecutablePath: "/bin/zsh",
            hasLiveAgentSession: false
        ))
        #expect(!AgentSessionActions.isTerminalSurfaceIdle(
            processExited: false,
            isShowingVisualAgent: true,
            isAtEmptyPrompt: true,
            isWaitingForInput: true,
            foregroundExecutablePath: "/bin/zsh",
            hasLiveAgentSession: false
        ))
        #expect(!AgentSessionActions.isTerminalSurfaceIdle(
            processExited: false,
            isShowingVisualAgent: false,
            isAtEmptyPrompt: true,
            isWaitingForInput: true,
            foregroundExecutablePath: "/bin/zsh",
            hasLiveAgentSession: true
        ))

        // Same directory -> raw command without redundant cd.
        #expect(AgentSessionActions.currentTerminalCommand(
            "claude --resume abc",
            workingDirectory: "/Users/dev/project",
            currentDirectory: "/Users/dev/project/",
            remoteEndpoint: nil,
            directoryExists: { _ in true }
        ) == "claude --resume abc")

        // Different existing directory -> prepends quoted cd --.
        #expect(AgentSessionActions.currentTerminalCommand(
            "claude --resume abc",
            workingDirectory: "/Users/dev/other project",
            currentDirectory: "/Users/dev/project",
            remoteEndpoint: nil,
            directoryExists: { _ in true }
        ) == "cd -- '/Users/dev/other project' && claude --resume abc")

        // Remote SSH session -> wraps in ssh -t command.
        let endpoint = RemoteWorkspaceEndpoint(
            surfaceId: "SURF-REMOTE-1",
            hostKey: "dev@example.com",
            displayHost: "example.com",
            sshTarget: "dev@example.com",
            port: 2222,
            controlSocketPath: nil,
            remotePath: "/srv/app"
        )
        let remoteCmd = AgentSessionActions.currentTerminalCommand(
            "claude --resume abc",
            workingDirectory: "/srv/app",
            currentDirectory: "/Users/dev/project",
            remoteEndpoint: endpoint
        )
        #expect(remoteCmd.hasPrefix("ssh -t -p 2222 "))
        #expect(remoteCmd.contains("claude --resume abc"))
    }

    @Test func removingLastMaterializedSurfaceStillClosesWindow() async throws {
        let controller = try makeController()
        defer { controller.close() }
        controller.configurePendingRestoration(try tabState(id: UUID()), cachedTitle: "Restored")
        controller.enablePendingRestorationActivation()
        try await finishRestoration(controller)
        #expect(!controller.surfaceTree.isEmpty)
        #expect(!controller.isClosingWindow)
        let window = try #require(controller.window)
        controller.surfaceTree = .init()
        #expect(controller.isClosingWindow)
        #expect(window.contentView == nil)
        #expect(controller.tabsModel == nil)
    }

    @Test func hibernatingLiveTabKeepsWindowOpenInTabRail() async throws {
        let controller = try makeController()
        defer { controller.close() }
        let id = UUID()
        controller.configurePendingRestoration(
            try tabState(id: id, title: "Idle Agent", pwd: "/tmp/project"),
            cachedTitle: "Idle Agent"
        )
        controller.enablePendingRestorationActivation()
        try await finishRestoration(controller)
        #expect(!controller.surfaceTree.isEmpty)
        #expect(!controller.isClosingWindow)
        let window = try #require(controller.window)

        let didHibernate = controller.hibernateForMemorySavings()
        #expect(didHibernate)
        #expect(!controller.isClosingWindow)
        #expect(controller.isHibernated)
        #expect(controller.hasDeferredSurfaces)
        #expect(controller.surfaceTree.isEmpty)
        #expect(window.contentView is TerminalViewContainer)
        let model = try #require(controller.tabsModel)
        #expect(model.tabs.count == 1)
        #expect(model.tabs.first?.isHibernated == true)
        #expect(model.tabs.first?.pwd == "/tmp/project")

        // Waking the hibernated tab must materialize its surface again.
        try await finishRestoration(controller)
        #expect(!controller.isHibernated)
        #expect(!controller.hasDeferredSurfaces)
        #expect(controller.surfaceTree.first?.id == id)
        #expect(!controller.isClosingWindow)
    }

    @Test func shouldCloseWindowAfterSurfaceTreeChangeRespectsHibernationAndDeferredState() {
        #expect(TerminalController.shouldCloseWindowAfterSurfaceTreeChange(
            fromWasEmpty: false,
            toIsEmpty: true,
            isClosingWindow: false,
            isHibernated: false,
            hasDeferredSurfaces: false
        ))
        #expect(!TerminalController.shouldCloseWindowAfterSurfaceTreeChange(
            fromWasEmpty: false,
            toIsEmpty: true,
            isClosingWindow: false,
            isHibernated: true,
            hasDeferredSurfaces: true
        ))
        #expect(!TerminalController.shouldCloseWindowAfterSurfaceTreeChange(
            fromWasEmpty: false,
            toIsEmpty: true,
            isClosingWindow: false,
            isHibernated: false,
            hasDeferredSurfaces: true
        ))
        #expect(!TerminalController.shouldCloseWindowAfterSurfaceTreeChange(
            fromWasEmpty: true,
            toIsEmpty: true,
            isClosingWindow: false,
            isHibernated: false,
            hasDeferredSurfaces: false
        ))
    }

    @Test func malformedPendingTabCreatesFallbackWithoutClosingWindow() async throws {
        let controller = try makeController()
        defer { controller.close() }
        let malformed = try JSONDecoder().decode(
            SessionPersistence.PersistedTabState.self,
            from: Data("{\"surfaceTree\":\"invalid\"}".utf8))
        controller.configurePendingRestoration(malformed, cachedTitle: "Restored")
        let content = try #require(controller.window?.contentView)
        controller.enablePendingRestorationActivation()
        try await finishRestoration(controller)
        #expect(!controller.isClosingWindow)
        #expect(!controller.terminalIsRestoring)
        #expect(!controller.surfaceTree.isEmpty)
        #expect(controller.window?.contentView === content)
        #expect(controller.tabsModel != nil)
    }

    @Test func deferredTabKeepsTitleAndDirectoryWithoutStartingSurface() throws {
        let controller = try makeController()
        defer { controller.close() }
        let id = UUID()
        let state = try tabState(id: id, title: "Saved task", pwd: "/tmp/project")
        SessionPersistence.updateTitleMetadata(surfaceIDs: [id], title: "Latest task")
        controller.configurePendingRestoration(state, cachedTitle: "Latest task")
        controller.focusedSurfaceDidChange(to: nil)
        controller.titleOverride = nil
        let model = try #require(controller.tabsModel)
        model.rebuild()
        let tab = try #require(model.tabs.first)
        #expect(controller.surfaceTree.isEmpty)
        #expect(controller.window?.title == "Latest task")
        #expect(SessionPersistence.latestTitle(for: [id]) == "Latest task")
        #expect(tab.title == "Latest task")
        #expect(tab.pwd == "/tmp/project")
        #expect(tab.hasDeferredSurfaces)
        #expect(tab.titleOpacity == 0.8)
        #expect(VerticalTabRail.groupPath(for: tab) == "/tmp/project")
        #expect(tab.surfaceTitles.map(\.id) == [id])
        #expect(tab.surfaceTitles.first?.title == "Saved task")
        #expect(tab.surfaceTitles.first?.isFocused == true)
    }

    @Test func deferredTabsGroupBeforeAnyTabIsVisited() throws {
        let controllers = try (0..<3).map { _ in try makeController() }
        defer { controllers.forEach { $0.close() } }
        let paths = ["/tmp/project-a", "/tmp/project-b", "/tmp/project-a"]
        for (index, controller) in controllers.enumerated() {
            let title = "Saved task \(index)"
            controller.configurePendingRestoration(
                try tabState(id: UUID(), title: title, pwd: paths[index]), cachedTitle: title)
        }
        let window = try #require(controllers[0].window)
        for controller in controllers.dropFirst() {
            let tabWindow = try #require(controller.window)
            #expect(window.addTabbedWindowSafely(tabWindow, ordered: .above))
        }
        let model = try #require(controllers[0].tabsModel)
        model.rebuild()
        #expect(model.tabs.count == 3)
        #expect(Set(model.tabs.map(\.title)) == Set(["Saved task 0", "Saved task 1", "Saved task 2"]))
        #expect(controllers.allSatisfy { $0.surfaceTree.isEmpty })
        #expect(model.tabs.allSatisfy { $0.hasDeferredSurfaces })
        #expect(model.tabs.allSatisfy { !VerticalTabRail.groupPath(for: $0).isEmpty })
        let grouped = WindowTabsModel.visualOrder(for: model.tabs, autoGroup: true)
        #expect(grouped.map { VerticalTabRail.groupPath(for: $0) }
            == ["/tmp/project-a", "/tmp/project-a", "/tmp/project-b"])
    }

    @Test func selectingDeferredRowShowsPlaceholderWithoutKeyNotification() async throws {
        let controller = try makeController()
        let window = try #require(controller.window)
        defer { window.delegate = controller; controller.close() }
        let id = UUID()
        controller.configurePendingRestoration(try tabState(id: id), cachedTitle: "Saved task")
        controller.enablePendingRestorationActivation()
        let model = try #require(controller.tabsModel)
        model.rebuild()
        let tab = try #require(model.tabs.first)
        // Already-key tabs need not emit another key notification.
        window.delegate = nil
        model.select(tab)
        #expect(controller.terminalIsRestoring)
        #expect(controller.surfaceTree.isEmpty)
        #expect(window.isVisible)
        #expect(window.contentView is TerminalViewContainer)
        try await finishRestoration(controller)
        model.rebuild()
        #expect(controller.surfaceTree.first?.id == id)
        #expect(controller.deferredSurfaceMetadata.isEmpty)
        #expect(model.tabs.first?.titleOpacity == 1)
        #expect(!controller.isClosingWindow)
    }

    @Test func visibleTabStartsFromActualPlaceholderAppearance() async throws {
        let controller = try makeController()
        defer { controller.close() }
        let id = UUID()
        controller.configurePendingRestoration(try tabState(id: id), cachedTitle: "Visible placeholder")
        controller.enablePendingRestorationActivation()
        let window = try #require(controller.window)
        window.setContentSize(NSSize(width: 700, height: 500))
        let model = try #require(controller.tabsModel)
        model.rebuild()
        model.select(try #require(model.tabs.first))

        // Do not invoke the placeholder callback manually: the real view must start loading.
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                for await restoring in controller.$terminalIsRestoring.values {
                    if !restoring && !controller.hasDeferredSurfaces { return }
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(3))
                throw RestorationPlaceholderTestError.timedOut
            }
            _ = try await group.next()
            group.cancelAll()
        }
        #expect(controller.surfaceTree.first?.id == id)
        #expect(window.isVisible)
        #expect(!controller.terminalIsRestoring)
    }

    @Test func rapidTabSwitchCancelsOldRequestWithoutCreatingItsSurface() async throws {
        let first = try makeController()
        let second = try makeController()
        defer { first.close(); second.close() }
        let firstID = UUID()
        let secondID = UUID()
        first.configurePendingRestoration(try tabState(id: firstID), cachedTitle: "First")
        second.configurePendingRestoration(try tabState(id: secondID), cachedTitle: "Second")
        first.enablePendingRestorationActivation()
        second.enablePendingRestorationActivation()
        let firstWindow = try #require(first.window)
        let secondWindow = try #require(second.window)
        #expect(firstWindow.addTabbedWindowSafely(secondWindow, ordered: .above))
        let model = try #require(first.tabsModel)
        model.rebuild()
        let firstTab = try #require(model.tabs.first { $0.window === firstWindow })
        let secondTab = try #require(model.tabs.first { $0.window === secondWindow })
        model.select(firstTab)
        first.restorationPlaceholderDidAppear()
        let oldTask = try #require(first.pendingRestorationTask)
        model.select(secondTab)
        #expect(!first.terminalIsRestoring)
        #expect(second.terminalIsRestoring)
        await oldTask.value
        #expect(first.surfaceTree.isEmpty)
        #expect(first.hasDeferredSurfaces)
        #expect(firstWindow.tabGroup?.selectedWindow === secondWindow)
        try await finishRestoration(second)
        #expect(second.surfaceTree.first?.id == secondID)
        #expect(first.surfaceTree.isEmpty)
        #expect(secondWindow.isVisible)
        #expect(firstWindow.tabGroup?.selectedWindow === secondWindow)
    }

    @Test func closingDuringRestorationDoesNotReopenWindow() async throws {
        let controller = try makeController()
        controller.configurePendingRestoration(try tabState(id: UUID()), cachedTitle: "Restored")
        controller.enablePendingRestorationActivation()
        let window = try #require(controller.window)
        controller.activatePendingRestorationIfNeeded()
        controller.restorationPlaceholderDidAppear()
        let task = try #require(controller.pendingRestorationTask)
        controller.close()
        await task.value
        #expect(controller.isClosingWindow)
        #expect(!window.isVisible)
        #expect(window.contentView == nil)
        #expect(controller.surfaceTree.isEmpty)
        #expect(controller.pendingRestorationTask == nil)
    }

    @Test func metadataEditsDuringPreparationAreNotOverwritten() async throws {
        let controller = try makeController()
        defer { controller.close() }
        controller.configurePendingRestoration(try tabState(id: UUID()), cachedTitle: "Original")
        controller.enablePendingRestorationActivation()
        controller.activatePendingRestorationIfNeeded()
        controller.restorationPlaceholderDidAppear()
        let task = try #require(controller.pendingRestorationTask)
        controller.titleOverride = "Renamed during loading"
        controller.rightSidebarSelectedModule = .history
        (controller.window as? TerminalWindow)?.tabColor = .teal
        await task.value
        #expect(controller.titleOverride == "Renamed during loading")
        #expect(controller.rightSidebarSelectedModule == .history)
        #expect((controller.window as? TerminalWindow)?.tabColor == .teal)
        #expect(!controller.hasDeferredSurfaces)
    }

    private func finishRestoration(_ controller: TerminalController) async throws {
        controller.activatePendingRestorationIfNeeded()
        // Drive the same callback SwiftUI emits after mounting the placeholder.
        controller.restorationPlaceholderDidAppear()
        let task = try #require(controller.pendingRestorationTask)
        await task.value
    }

    private func makeController() throws -> TerminalController {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        #expect(delegate.ghostty.readiness == .ready)
        return TerminalController(delegate.ghostty, withSurfaceTree: .init())
    }

    private func tabState(
        id: UUID, title: String = "Restored task", pwd: String = "/tmp"
    ) throws -> SessionPersistence.PersistedTabState {
        try JSONDecoder().decode(SessionPersistence.PersistedTabState.self, from: Data("""
        {
          "focusedSurface": "\(id.uuidString)",
          "surfaceTree": {
            "version": 1,
            "root": { "view": { "uuid": "\(id.uuidString)", "pwd": "\(pwd)", "title": "\(title)" } }
          }
        }
        """.utf8))
    }
}
