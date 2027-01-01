import AppKit
import AdeckHUD
import Combine
import GhosttyKit
import Testing
@testable import Adeck

@Suite(.serialized)
@MainActor
struct TabGroupChromeCoordinatorTests {
    private func makeTab(title: String) throws -> (NSWindow, TerminalController, TerminalWorkspaceHostView) {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let controller = TerminalController(delegate.ghostty, withSurfaceTree: .init())
        let window = try #require(controller.window)
        window.isReleasedWhenClosed = false
        window.title = title
        let state = try JSONDecoder().decode(SessionPersistence.PersistedTabState.self, from: Data("""
        {
          "focusedSurface": "\(UUID().uuidString)",
          "surfaceTree": {
            "version": 1,
            "root": { "view": { "uuid": "\(UUID().uuidString)", "pwd": "/tmp/\(title)", "title": "\(title)" } }
          }
        }
        """.utf8))
        controller.configurePendingRestoration(state, cachedTitle: title)
        let hostView = try #require(controller.workspaceHostView)
        return (window, controller, hostView)
    }

    @Test func tabGroupSharesSingleChromeViewsAndReparentsAcrossTabs() throws {
        let (windowA, controllerA, hostA) = try makeTab(title: "Alpha")
        let (windowB, controllerB, hostB) = try makeTab(title: "Beta")
        defer {
            controllerB.close()
            controllerA.close()
        }

        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)
        windowA.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)
        windowB.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)

        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerA, in: windowA)
        let coordA = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: windowA))
        let rightViewA = try #require(coordA.currentRightSidebarView)
        #expect(rightViewA.superview === hostA.trailingSidebarSlot)

        // Layout Tab A and capture its center terminal slot frame.
        hostA.layoutSubtreeIfNeeded()
        let centerFrameA = hostA.centerWorkspaceSlot.frame
        #expect(centerFrameA.width > 0)

        // Switch to Tab B: must reuse the exact same coordinator and reparent the exact
        // same NSView instance into Tab B's slot without recreating views.
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerB, in: windowB)
        let coordB = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: windowB))
        #expect(coordA === coordB)
        #expect(coordB.currentRightSidebarView === rightViewA)
        #expect(rightViewA.superview === hostB.trailingSidebarSlot)
        #expect(hostA.trailingSidebarSlot.subviews.isEmpty)

        // Tab A's center slot keeps the exact same frame when chrome moves out,
        // preventing background PTY TIOCSWINSZ reflows during tab switching.
        hostA.layoutSubtreeIfNeeded()
        #expect(hostA.centerWorkspaceSlot.frame == centerFrameA)

        // Re-activating the already-active tab performs zero extra reparents.
        let countBefore = coordB.reparentCount
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerB, in: windowB)
        #expect(coordB.reparentCount == countBefore)
    }

    @Test func closingAllTabsReleasesCoordinator() throws {
        let (windowA, controllerA, _) = try makeTab(title: "Solo")
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerA, in: windowA)
        #expect(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: windowA) != nil)

        controllerA.close()
        #expect(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: windowA) == nil)
    }

    @Test func liveFiveTabSelectAndReparentFlowPreservesSingleAppKitRailAndSidebar() throws {
        TabSwitchProfiler.shared.reset()
        var tabs: [(NSWindow, TerminalController, TerminalWorkspaceHostView)] = []
        for idx in 0..<5 {
            let item = try makeTab(title: "LiveTab-\(idx)")
            item.0.setFrame(NSRect(x: 120, y: 120, width: 1180, height: 760), display: false)
            tabs.append(item)
        }
        defer {
            for (_, controller, _) in tabs.reversed() {
                controller.close()
            }
        }

        let baseWindow = tabs[0].0
        baseWindow.orderFront(nil)
        for idx in 1..<tabs.count {
            _ = tabs[idx - 1].0.addTabbedWindowSafely(tabs[idx].0, ordered: .above)
        }

        let model0 = try #require(tabs[0].1.tabsModel)
        model0.rebuild(assumingSelected: baseWindow)
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: tabs[0].1, in: baseWindow)

        let coord = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: baseWindow))
        let sharedRight = try #require(coord.currentRightSidebarView)
        #expect(sharedRight is RightSidebarAppKitShellView)
        let sharedLeft = coord.currentLeftRailView
        if let left = sharedLeft {
            #expect(left is VerticalTabRailAppKitView)
        }

        // Drive real tab selection via WindowTabsModel.select across all 5 live windows.
        let orderedTabs = model0.tabs
        #expect(orderedTabs.count == 5)
        for targetIdx in [2, 4, 1, 3, 0, 4, 2] {
            let target = tabs[targetIdx]
            if let tabRow = orderedTabs.first(where: { $0.window === target.0 }) {
                model0.select(tabRow)
                #expect(coord.currentRightSidebarView === sharedRight)
                #expect(sharedRight.superview === target.2.trailingSidebarSlot)
                if let left = sharedLeft {
                    #expect(left.superview === target.2.leadingRailSlot)
                }
                #expect(target.2.isUsingPureAppKitCenterFastPath)
            }
        }
    }

    @Test func backgroundTabsNeverStealAdeckDaemonOverlayFromActiveTab() throws {
        let wasEnabled = ExperimentalFeaturesSettings.shared.adeckDaemonEnabled
        ExperimentalFeaturesSettings.shared.adeckDaemonEnabled = true
        defer {
            ExperimentalFeaturesSettings.shared.adeckDaemonEnabled = wasEnabled
        }

        let (windowA, controllerA, hostA) = try makeTab(title: "Tab-A")
        let (windowB, controllerB, hostB) = try makeTab(title: "Tab-B")
        let (windowC, controllerC, hostC) = try makeTab(title: "Tab-C")
        defer {
            AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: windowC)
            controllerC.close()
            controllerB.close()
            controllerA.close()
        }

        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)
        _ = windowB.addTabbedWindowSafely(windowC, ordered: .above)
        for win in [windowA, windowB, windowC] {
            win.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)
        }

        // Activate Tab C as the visible tab in the 3-tab group.
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerC, in: windowC)
        let coord = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: windowC))

        // Open a AdeckDaemon Bot session: all three TerminalWorkspaceHostViews observe
        // `$presentedConversationByScope`, but only active Tab C may own `adeckDaemonView`.
        AdeckDaemonRailWorkspaceStore.shared.openSession("test-conv-no-steal", in: windowC)
        hostC.layoutSubtreeIfNeeded()

        if controllerC.ghostty.config.macosWindowTabs == .left {
            let saView = try #require(coord.currentAdeckDaemonView)
            #expect(saView.superview === hostC.adeckDaemonSlot)
            #expect(hostA.adeckDaemonSlot.subviews.isEmpty)
            #expect(hostB.adeckDaemonSlot.subviews.isEmpty)
            #expect(!hostC.adeckDaemonSlot.isHidden)
            #expect(hostC.centerWorkspaceSlot.isHidden)
            #expect(hostC.adeckDaemonSlot.frame.width > 0)
            #expect(hostC.adeckDaemonSlot.frame.height > 0)

            // Exiting AdeckDaemon restores Tab C's terminal canvas cleanly.
            AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: windowC)
            hostC.layoutSubtreeIfNeeded()
            #expect(hostC.adeckDaemonSlot.isHidden)
            #expect(!hostC.centerWorkspaceSlot.isHidden)

            // Opening a file preview tool tab while an inline Bot/Cron session is
            // visible must dismiss the Bot overlay so the opened tab is immediately visible.
            AdeckDaemonRailWorkspaceStore.shared.openSession("test-conv-reveal-tool", in: windowC)
            hostC.layoutSubtreeIfNeeded()
            #expect(!hostC.adeckDaemonSlot.isHidden)
            #expect(hostC.centerWorkspaceSlot.isHidden)

            let tempFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("adeck-tool-reveal-\(UUID().uuidString).md")
            try Data("# Hello\n".utf8).write(to: tempFile)
            defer {
                controllerC.embeddedToolDeck.closeActiveToolTab(confirmIfDirty: false)
                try? FileManager.default.removeItem(at: tempFile)
            }
            #expect(EmbeddedToolTabManager.shared.openFilePreview(
                url: tempFile,
                kind: .markdown,
                systemOpenKind: .text,
                lineRange: nil,
                over: windowC
            ))
            hostC.layoutSubtreeIfNeeded()
            #expect(hostC.adeckDaemonSlot.isHidden)
            #expect(!hostC.centerWorkspaceSlot.isHidden)
            #expect(AdeckDaemonRailWorkspaceStore.shared.presentedConversationID(for: windowC) == nil)
        }
    }

    @Test
    func sharedRightSidebarStateCoalescesMultiPropertyUpdatesIntoSingleEmission() throws {
        guard let appDelegate = NSApp.delegate as? AppDelegate else { return }
        let controller = TerminalController(appDelegate.ghostty)
        defer { controller.close() }

        let state = SharedRightSidebarState()
        var emissions = 0
        let cancellable = state.objectWillChange.sink {
            emissions += 1
        }
        defer { cancellable.cancel() }

        let dirA = URL(fileURLWithPath: "/tmp/adeck-sidebar-coalesce-a", isDirectory: true)
        state.update(
            controller: controller,
            surface: nil,
            rootURL: dirA,
            selectedModuleOverride: .changes,
            isExpandedOverride: false
        )
        #expect(emissions == 1)
        #expect(state.selectedModule == .changes)
        #expect(state.isExpanded == false)
        #expect(state.rootURL == dirA)

        // Identical update must emit zero notifications.
        state.update(
            controller: controller,
            surface: nil,
            rootURL: dirA,
            selectedModuleOverride: .changes,
            isExpandedOverride: false
        )
        #expect(emissions == 1)

        // Changing multiple fields again emits at most one coalesced notification.
        let dirB = URL(fileURLWithPath: "/tmp/adeck-sidebar-coalesce-b", isDirectory: true)
        state.update(
            controller: controller,
            surface: nil,
            rootURL: dirB,
            selectedModuleOverride: .fileTree,
            isExpandedOverride: true
        )
        #expect(emissions == 2)
        #expect(state.selectedModule == .fileTree)
        #expect(state.isExpanded == true)
        #expect(state.rootURL == dirB)
    }

    @Test
    func subProjectPathFormattingMatchesLeftRailShortenedSingleLineRule() {
        #expect(
            TerminalWindowTitleFormatter.shortenedPath("~/Projects/Works/MobileApp/AppCore")
                == ".../Works/MobileApp/AppCore"
        )
        #expect(
            TerminalWindowTitleFormatter.shortenedPath("~/Projects/adeck")
                == "~/Projects/adeck"
        )
    }

    @Test
    func canonicalLocalDirectoryUnifiesLeftRailAndRightSidebarIncludingDeferredTabs() {
        #expect(
            WorkspaceTargetResolver.canonicalLocalDirectoryPath(
                for: nil,
                deferredWorkingDirectory: "/Users/example/Projects/Work/sample-workspace-v2"
            ) == "/Users/example/Projects/Work/sample-workspace-v2"
        )
        #expect(
            WorkspaceTargetResolver.canonicalLocalDirectoryURL(
                for: nil,
                deferredWorkingDirectory: "/Users/example/Projects/Work/sample-workspace-v2"
            )?.path == "/Users/example/Projects/Work/sample-workspace-v2"
        )
        #expect(
            WorkspaceTargetResolver.canonicalLocalDirectoryPath(
                for: nil,
                deferredWorkingDirectory: "   "
            ) == nil
        )
    }

    private static func pumpMainRunLoop(seconds: TimeInterval = 0.15) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    @Test
    func rightAgentSidebarModelDirectoryFollowsTabSwitchesAcrossReparenting() throws {
        let wasExpanded = RightSidebarVisibility.shared.isExpanded
        RightSidebarVisibility.shared.expand()
        defer {
            if !wasExpanded {
                RightSidebarVisibility.shared.toggle()
            }
        }

        let (windowA, controllerA, _) = try makeTab(title: "AlphaDir")
        let (windowB, controllerB, _) = try makeTab(title: "BetaDir")
        defer {
            controllerB.close()
            controllerA.close()
        }

        controllerA.rightSidebarSelectedModule = .agent
        controllerB.rightSidebarSelectedModule = .agent
        controllerA.rightSidebarIsExpanded = true
        controllerB.rightSidebarIsExpanded = true

        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)
        windowA.setFrame(NSRect(x: 100, y: 100, width: 1200, height: 800), display: false)
        windowB.setFrame(NSRect(x: 100, y: 100, width: 1200, height: 800), display: false)

        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerA, in: windowA)

        let coord = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: windowA))
        #expect(coord.rightSidebarState.rootURL?.path == "/tmp/AlphaDir")
        #expect(coord.rightSidebarState.agentHistoryModel.directoryURL?.path == "/tmp/AlphaDir")
        #expect(coord.rightSidebarState.agentHistoryModel.directoryPath.contains("AlphaDir"))

        // Switch to Tab B (reparenting shared right sidebar from windowA to windowB):
        // AgentHistorySidebarModel must update synchronously with zero reliance on
        // SwiftUI `.onChange` firing across NSHostingView reparenting.
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerB, in: windowB)
        #expect(coord.rightSidebarState.rootURL?.path == "/tmp/BetaDir")
        #expect(coord.rightSidebarState.agentHistoryModel.directoryURL?.path == "/tmp/BetaDir")
        #expect(coord.rightSidebarState.agentHistoryModel.directoryPath.contains("BetaDir"))

        // Switch back to Tab A.
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerA, in: windowA)
        #expect(coord.rightSidebarState.rootURL?.path == "/tmp/AlphaDir")
        #expect(coord.rightSidebarState.agentHistoryModel.directoryURL?.path == "/tmp/AlphaDir")
        #expect(coord.rightSidebarState.agentHistoryModel.directoryPath.contains("AlphaDir"))

        // Switching module to Changes on Tab A, moving to Tab B, then switching
        // back to Agent must bind AgentHistorySidebarModel directly to Tab B.
        coord.rightSidebarState.setSelectedModule(.changes)
        controllerB.rightSidebarSelectedModule = .changes
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerB, in: windowB)
        coord.rightSidebarState.setSelectedModule(.agent)
        #expect(coord.rightSidebarState.agentHistoryModel.directoryURL?.path == "/tmp/BetaDir")
        #expect(coord.rightSidebarState.agentHistoryModel.directoryPath.contains("BetaDir"))

        // When AppKit changes the group's selected tab and relabelTabs /
        // `.ghosttyTabsDidChange` fires, the coordinator reconciles activeWindow
        // and retargets AgentHistorySidebarModel automatically.
        windowB.orderFront(nil)
        windowA.tabGroup?.selectedWindow = windowB
        NotificationCenter.default.post(name: .ghosttyTabsDidChange, object: windowA.tabGroup)
        #expect(coord.activeWindow === windowB)
        #expect(coord.rightSidebarState.rootURL?.path == "/tmp/BetaDir")
        #expect(coord.rightSidebarState.agentHistoryModel.directoryURL?.path == "/tmp/BetaDir")

        windowA.tabGroup?.selectedWindow = windowA
        NotificationCenter.default.post(name: .ghosttyTabsDidChange, object: windowA.tabGroup)
        #expect(windowA.tabGroup?.selectedWindow === windowA)
        #expect(coord.activeWindow === windowA)
        #expect(coord.rightSidebarState.rootURL?.path == "/tmp/AlphaDir")
        // Tab A remembered `.changes`; switching it back to `.agent` must immediately
        // retarget AgentHistorySidebarModel to Tab A's directory.
        #expect(coord.rightSidebarState.selectedModule == .changes)
        coord.rightSidebarState.setSelectedModule(.agent)
        #expect(coord.rightSidebarState.agentHistoryModel.directoryURL?.path == "/tmp/AlphaDir")
        #expect(coord.rightSidebarState.agentHistoryModel.directoryPath.contains("AlphaDir"))
    }

    @Test
    func rightAgentSidebarFollowsLiveTerminalSurfaceTabSwitches() throws {
        let wasExpanded = RightSidebarVisibility.shared.isExpanded
        RightSidebarVisibility.shared.expand()
        defer {
            if !wasExpanded {
                RightSidebarVisibility.shared.toggle()
            }
        }

        let fm = FileManager.default
        let dirA = fm.temporaryDirectory.appendingPathComponent("adeck-live-tab-a-\(UUID().uuidString)", isDirectory: true)
        let dirB = fm.temporaryDirectory.appendingPathComponent("adeck-live-tab-b-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: dirA)
            try? fm.removeItem(at: dirB)
        }

        let delegate = try #require(NSApp.delegate as? AppDelegate)
        var cfgA = Ghostty.SurfaceConfiguration()
        cfgA.workingDirectory = dirA.path
        var cfgB = Ghostty.SurfaceConfiguration()
        cfgB.workingDirectory = dirB.path

        let controllerA = TerminalController(delegate.ghostty, withBaseConfig: cfgA)
        let controllerB = TerminalController(delegate.ghostty, withBaseConfig: cfgB)
        defer {
            controllerB.close()
            controllerA.close()
        }

        let windowA = try #require(controllerA.window)
        let windowB = try #require(controllerB.window)
        windowA.isReleasedWhenClosed = false
        windowB.isReleasedWhenClosed = false
        controllerA.rightSidebarSelectedModule = .agent
        controllerB.rightSidebarSelectedModule = .agent
        controllerA.rightSidebarIsExpanded = true
        controllerB.rightSidebarIsExpanded = true

        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)
        windowA.setFrame(NSRect(x: 100, y: 100, width: 1200, height: 800), display: true)
        windowB.setFrame(NSRect(x: 100, y: 100, width: 1200, height: 800), display: true)
        windowA.orderFront(nil)

        // Wait briefly for the live shells to spawn and bind cwd.
        Self.pumpMainRunLoop(seconds: 0.5)

        let model = try #require(controllerA.tabsModel)
        model.rebuild(assumingSelected: windowA)
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerA, in: windowA)
        Self.pumpMainRunLoop(seconds: 0.15)

        let coord = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: windowA))
        let tabRowA = try #require(model.tabs.first(where: { $0.window === windowA }))
        let tabRowB = try #require(model.tabs.first(where: { $0.window === windowB }))
        #expect(tabRowA.pwd?.hasSuffix(dirA.lastPathComponent) == true)
        #expect(tabRowB.pwd?.hasSuffix(dirB.lastPathComponent) == true)

        // Left rail tab pwd and right Agent sidebar directory must match on Tab A.
        #expect(coord.rightSidebarState.rootURL?.lastPathComponent == dirA.lastPathComponent)
        #expect(coord.rightSidebarState.agentHistoryModel.directoryURL?.lastPathComponent == dirA.lastPathComponent)
        #expect(coord.rightSidebarState.agentHistoryModel.directoryPath.contains(dirA.lastPathComponent))

        // Switch to Tab B via WindowTabsModel.select (exact left-rail click flow).
        model.select(tabRowB)
        Self.pumpMainRunLoop(seconds: 0.15)
        #expect(coord.rightSidebarState.rootURL?.lastPathComponent == dirB.lastPathComponent)
        #expect(coord.rightSidebarState.agentHistoryModel.directoryURL?.lastPathComponent == dirB.lastPathComponent)
        #expect(coord.rightSidebarState.agentHistoryModel.directoryPath.contains(dirB.lastPathComponent))

        // Switch back to Tab A.
        model.select(tabRowA)
        Self.pumpMainRunLoop(seconds: 0.15)
        #expect(coord.rightSidebarState.rootURL?.lastPathComponent == dirA.lastPathComponent)
        #expect(coord.rightSidebarState.agentHistoryModel.directoryURL?.lastPathComponent == dirA.lastPathComponent)
        #expect(coord.rightSidebarState.agentHistoryModel.directoryPath.contains(dirA.lastPathComponent))
    }

    @Test func mostRecentlyVisitedSiblingTracksActivationOrderAndHandlesClose() throws {
        let (windowA, controllerA, _) = try makeTab(title: "MRU-A")
        let (windowB, controllerB, _) = try makeTab(title: "MRU-B")
        let (windowC, controllerC, _) = try makeTab(title: "MRU-C")
        defer {
            controllerC.close()
            controllerB.close()
            controllerA.close()
        }

        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)
        _ = windowB.addTabbedWindowSafely(windowC, ordered: .above)
        let tabGroup = try #require(windowA.tabGroup)

        // Visit order: A -> B -> A -> C.
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerA, in: windowA)
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerB, in: windowB)
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerA, in: windowA)
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerC, in: windowC)

        let coord = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: windowC))
        let preferred = coord.mostRecentlyVisitedSibling(excluding: windowC, in: tabGroup)
        #expect(preferred === windowA)

        // Detaching A leaves B as the most recently visited sibling of C.
        coord.detach(window: windowA)
        let fallback = coord.mostRecentlyVisitedSibling(excluding: windowC, in: tabGroup)
        #expect(fallback === windowB)
    }

    private func findRailTableView(in view: NSView?) -> NSTableView? {
        guard let view else { return nil }
        if let tv = view as? NSTableView { return tv }
        for sub in view.subviews {
            if let found = findRailTableView(in: sub) { return found }
        }
        return nil
    }

    @Test func tabSwitchRestoresTerminalFirstResponderEvenWithActiveHistorySearch() throws {
        let wasRightExpanded = RightSidebarVisibility.shared.isExpanded
        RightSidebarVisibility.shared.expand()
        defer {
            if !wasRightExpanded {
                RightSidebarVisibility.shared.toggle()
            }
        }

        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let controllerA = TerminalController(delegate.ghostty)
        let controllerB = TerminalController(delegate.ghostty)
        let controllerC = TerminalController(delegate.ghostty)
        defer {
            controllerC.close()
            controllerB.close()
            controllerA.close()
        }

        let windowA = try #require(controllerA.window)
        let windowB = try #require(controllerB.window)
        let windowC = try #require(controllerC.window)
        for (window, controller) in [(windowA, controllerA), (windowB, controllerB), (windowC, controllerC)] {
            window.isReleasedWhenClosed = false
            controller.rightSidebarSelectedModule = .agent
            controller.rightSidebarIsExpanded = true
            window.setFrame(NSRect(x: 100, y: 100, width: 1200, height: 800), display: true)
        }
        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)
        _ = windowB.addTabbedWindowSafely(windowC, ordered: .above)

        windowA.makeKeyAndOrderFront(nil)
        Self.pumpMainRunLoop(seconds: 0.3)

        let surfaceA = try #require(controllerA.surfaceTree.first)
        let surfaceB = try #require(controllerB.surfaceTree.first)
        let surfaceC = try #require(controllerC.surfaceTree.first)

        let model = try #require(controllerA.tabsModel)
        model.rebuild(assumingSelected: windowA)
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerA, in: windowA)
        Self.pumpMainRunLoop(seconds: 0.1)

        let tabRowA = try #require(model.tabs.first(where: { $0.window === windowA }))
        let tabRowB = try #require(model.tabs.first(where: { $0.window === windowB }))
        let tabRowC = try #require(model.tabs.first(where: { $0.window === windowC }))

        // Activate a search query in the shared Right Sidebar History Session panel.
        let coord = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: windowA))
        coord.rightSidebarState.agentHistoryModel.searchQuery = "darkmode"
        defer {
            coord.rightSidebarState.agentHistoryModel.searchQuery = ""
        }
        Self.pumpMainRunLoop(seconds: 0.2)

        // Focus Tab A's terminal surface explicitly.
        windowA.makeFirstResponder(surfaceA)
        #expect(windowA.firstResponder === surfaceA)

        // 1. Switch A -> B via `WindowTabsModel.select`: must restore focus to
        // surfaceB (never leaving it on RailTableView or stealing it into the
        // reparented History Session search bar even after AutoFocus retries).
        windowB.tabGroup?.selectedWindow = windowB
        model.select(tabRowB)
        Self.pumpMainRunLoop(seconds: 0.25)
        #expect(coord.activeWindow === windowB)
        #expect(windowB.firstResponder === surfaceB)
        #expect(windowA.firstResponder === surfaceA)

        // 2. Switch B -> C -> A via real left-rail table mouseDown/mouseUp events.
        if let rail = coord.currentLeftRailView as? VerticalTabRailAppKitView,
           let tv = findRailTableView(in: rail) {
            #expect(!tv.acceptsFirstResponder)
            #expect(tv.refusesFirstResponder)
            #expect(rail.window === windowB)

            if let rowIdxC = rail.rows.firstIndex(where: { $0.tabID == tabRowC.id }) {
                windowB.layoutIfNeeded()
                rail.layoutSubtreeIfNeeded()
                let rectC = tv.rect(ofRow: rowIdxC)
                let ptC = tv.convert(NSPoint(x: rectC.midX, y: rectC.midY), to: nil)
                let downC = try #require(NSEvent.mouseEvent(
                    with: .leftMouseDown,
                    location: ptC,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: windowB.windowNumber,
                    context: nil,
                    eventNumber: 101,
                    clickCount: 1,
                    pressure: 1
                ))
                let upC = try #require(NSEvent.mouseEvent(
                    with: .leftMouseUp,
                    location: ptC,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime + 0.02,
                    windowNumber: windowC.windowNumber,
                    context: nil,
                    eventNumber: 102,
                    clickCount: 1,
                    pressure: 0
                ))
                NSApp.postEvent(upC, atStart: false)
                windowB.sendEvent(downC)
                // In headless test mode AppKit does not update tabGroup.selectedWindow
                // for inactive apps; keep it aligned before pumping the runloop.
                windowC.tabGroup?.selectedWindow = windowC
                Self.pumpMainRunLoop(seconds: 0.25)

                #expect(coord.activeWindow === windowC)
                #expect(windowC.firstResponder === surfaceC)
                #expect(windowB.firstResponder === surfaceB)
            }

            if let rowIdxA = rail.rows.firstIndex(where: { $0.tabID == tabRowA.id }) {
                windowC.layoutIfNeeded()
                rail.layoutSubtreeIfNeeded()
                let rectA = tv.rect(ofRow: rowIdxA)
                let ptA = tv.convert(NSPoint(x: rectA.midX, y: rectA.midY), to: nil)
                let downA = try #require(NSEvent.mouseEvent(
                    with: .leftMouseDown,
                    location: ptA,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: windowC.windowNumber,
                    context: nil,
                    eventNumber: 103,
                    clickCount: 1,
                    pressure: 1
                ))
                let upA = try #require(NSEvent.mouseEvent(
                    with: .leftMouseUp,
                    location: ptA,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime + 0.02,
                    windowNumber: windowA.windowNumber,
                    context: nil,
                    eventNumber: 104,
                    clickCount: 1,
                    pressure: 0
                ))
                NSApp.postEvent(upA, atStart: false)
                windowC.sendEvent(downA)
                windowA.tabGroup?.selectedWindow = windowA
                Self.pumpMainRunLoop(seconds: 0.25)

                #expect(coord.activeWindow === windowA)
                #expect(windowA.firstResponder === surfaceA)
                #expect(windowC.firstResponder === surfaceC)
            }
        }

        // 3. Switching away while a text input inside the shared right sidebar
        // holds firstResponder cleanly ends editing on the outgoing window and
        // focuses the destination tab's terminal surface.
        let rightSidebar = try #require(coord.currentRightSidebarView)
        let embeddedField = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 22))
        rightSidebar.addSubview(embeddedField)
        defer { embeddedField.removeFromSuperview() }
        windowA.makeFirstResponder(embeddedField)
        #expect(windowA.firstResponder is NSText || windowA.firstResponder === embeddedField)

        windowB.tabGroup?.selectedWindow = windowB
        model.select(tabRowB)
        Self.pumpMainRunLoop(seconds: 0.25)
        #expect(windowB.firstResponder === surfaceB)
        #expect(windowA.firstResponder === windowA)

        // Returning to Tab A restores its terminal surface immediately.
        windowA.tabGroup?.selectedWindow = windowA
        model.select(tabRowA)
        Self.pumpMainRunLoop(seconds: 0.25)
        #expect(windowA.firstResponder === surfaceA)
    }

    @Test func autoFocusAppearPolicySkipsReassertOnSharedChromeReparent() {
        // Standard popovers/sheets (reassertsOnReappear = true) always focus when enabled.
        #expect(AutoFocusAppearPolicy.shouldFocusOnAppear(
            focusOnAppear: true,
            reassertsOnReappear: true,
            hasHandledInitialAppear: true,
            triggerChanged: false
        ))

        // Shared reparented chrome (reassertsOnReappear = false):
        // - Focuses on initial appear when explicitly enabled.
        #expect(AutoFocusAppearPolicy.shouldFocusOnAppear(
            focusOnAppear: true,
            reassertsOnReappear: false,
            hasHandledInitialAppear: false,
            triggerChanged: false
        ))
        // - Does NOT steal focus when reparenting re-fires `.onAppear` with an unchanged trigger.
        #expect(!AutoFocusAppearPolicy.shouldFocusOnAppear(
            focusOnAppear: true,
            reassertsOnReappear: false,
            hasHandledInitialAppear: true,
            triggerChanged: false
        ))
        // - Focuses again if the user explicitly bumped the search trigger before reappear.
        #expect(AutoFocusAppearPolicy.shouldFocusOnAppear(
            focusOnAppear: true,
            reassertsOnReappear: false,
            hasHandledInitialAppear: true,
            triggerChanged: true
        ))
        // - Never focuses when disabled (e.g. leftover query across module switch with trigger == 0).
        #expect(!AutoFocusAppearPolicy.shouldFocusOnAppear(
            focusOnAppear: false,
            reassertsOnReappear: false,
            hasHandledInitialAppear: false,
            triggerChanged: true
        ))
    }

    @Test func terminalFocusRestorationPolicyProtectsOverlaysAndTextEditors() throws {
        // Uncovered terminal with window/chrome firstResponder should restore.
        #expect(TerminalFocusRestorationPolicy.shouldRestoreTerminalFirstResponder(
            isCoveredByOverlay: false,
            isFocusedToolDeckShowingToolTab: false,
            commandPaletteIsShowing: false,
            hasAgentSessionDrawer: false,
            hasAttachedSheet: false,
            hasActiveTerminalSearch: false,
            responderIsLiveSurfaceInTree: false,
            responderIsProtectedInteractiveInput: false
        ))

        // Overlays, tool tabs, active search, or active text/Winc editors must not be stolen from.
        #expect(!TerminalFocusRestorationPolicy.shouldRestoreTerminalFirstResponder(
            isCoveredByOverlay: true,
            isFocusedToolDeckShowingToolTab: false,
            commandPaletteIsShowing: false,
            hasAgentSessionDrawer: false,
            hasAttachedSheet: false,
            hasActiveTerminalSearch: false,
            responderIsLiveSurfaceInTree: false,
            responderIsProtectedInteractiveInput: false
        ))
        #expect(!TerminalFocusRestorationPolicy.shouldRestoreTerminalFirstResponder(
            isCoveredByOverlay: false,
            isFocusedToolDeckShowingToolTab: true,
            commandPaletteIsShowing: false,
            hasAgentSessionDrawer: false,
            hasAttachedSheet: false,
            hasActiveTerminalSearch: false,
            responderIsLiveSurfaceInTree: false,
            responderIsProtectedInteractiveInput: false
        ))
        #expect(!TerminalFocusRestorationPolicy.shouldRestoreTerminalFirstResponder(
            isCoveredByOverlay: false,
            isFocusedToolDeckShowingToolTab: false,
            commandPaletteIsShowing: true,
            hasAgentSessionDrawer: false,
            hasAttachedSheet: false,
            hasActiveTerminalSearch: false,
            responderIsLiveSurfaceInTree: false,
            responderIsProtectedInteractiveInput: false
        ))
        #expect(!TerminalFocusRestorationPolicy.shouldRestoreTerminalFirstResponder(
            isCoveredByOverlay: false,
            isFocusedToolDeckShowingToolTab: false,
            commandPaletteIsShowing: false,
            hasAgentSessionDrawer: true,
            hasAttachedSheet: false,
            hasActiveTerminalSearch: false,
            responderIsLiveSurfaceInTree: false,
            responderIsProtectedInteractiveInput: false
        ))
        #expect(!TerminalFocusRestorationPolicy.shouldRestoreTerminalFirstResponder(
            isCoveredByOverlay: false,
            isFocusedToolDeckShowingToolTab: false,
            commandPaletteIsShowing: false,
            hasAgentSessionDrawer: false,
            hasAttachedSheet: false,
            hasActiveTerminalSearch: true,
            responderIsLiveSurfaceInTree: false,
            responderIsProtectedInteractiveInput: false
        ))
        #expect(!TerminalFocusRestorationPolicy.shouldRestoreTerminalFirstResponder(
            isCoveredByOverlay: false,
            isFocusedToolDeckShowingToolTab: false,
            commandPaletteIsShowing: false,
            hasAgentSessionDrawer: false,
            hasAttachedSheet: false,
            hasActiveTerminalSearch: false,
            responderIsLiveSurfaceInTree: false,
            responderIsProtectedInteractiveInput: true
        ))

        // Explicit tab switch (preserveProtectedResponder: false) transfers focus
        // past protected text inputs, non-modal right drawers, and split tool
        // panes as long as the center terminal is visible and uncovered.
        #expect(TerminalFocusRestorationPolicy.shouldRestoreTerminalFirstResponder(
            isCoveredByOverlay: false,
            isFocusedToolDeckShowingToolTab: true,
            commandPaletteIsShowing: false,
            hasAgentSessionDrawer: true,
            hasAttachedSheet: false,
            hasActiveTerminalSearch: false,
            responderIsLiveSurfaceInTree: false,
            responderIsProtectedInteractiveInput: true,
            preserveProtectedResponder: false
        ))
        // Full-tab overlays, command palette, attached sheets, and active
        // terminal search still block even explicit tab-switch restoration.
        #expect(!TerminalFocusRestorationPolicy.shouldRestoreTerminalFirstResponder(
            isCoveredByOverlay: true,
            isFocusedToolDeckShowingToolTab: false,
            commandPaletteIsShowing: false,
            hasAgentSessionDrawer: false,
            hasAttachedSheet: false,
            hasActiveTerminalSearch: false,
            responderIsLiveSurfaceInTree: false,
            responderIsProtectedInteractiveInput: false,
            preserveProtectedResponder: false
        ))
        #expect(!TerminalFocusRestorationPolicy.shouldRestoreTerminalFirstResponder(
            isCoveredByOverlay: false,
            isFocusedToolDeckShowingToolTab: false,
            commandPaletteIsShowing: true,
            hasAgentSessionDrawer: false,
            hasAttachedSheet: false,
            hasActiveTerminalSearch: false,
            responderIsLiveSurfaceInTree: false,
            responderIsProtectedInteractiveInput: false,
            preserveProtectedResponder: false
        ))
        #expect(!TerminalFocusRestorationPolicy.shouldRestoreTerminalFirstResponder(
            isCoveredByOverlay: false,
            isFocusedToolDeckShowingToolTab: false,
            commandPaletteIsShowing: false,
            hasAgentSessionDrawer: false,
            hasAttachedSheet: true,
            hasActiveTerminalSearch: false,
            responderIsLiveSurfaceInTree: false,
            responderIsProtectedInteractiveInput: false,
            preserveProtectedResponder: false
        ))
        #expect(!TerminalFocusRestorationPolicy.shouldRestoreTerminalFirstResponder(
            isCoveredByOverlay: false,
            isFocusedToolDeckShowingToolTab: false,
            commandPaletteIsShowing: false,
            hasAgentSessionDrawer: false,
            hasAttachedSheet: false,
            hasActiveTerminalSearch: true,
            responderIsLiveSurfaceInTree: false,
            responderIsProtectedInteractiveInput: false,
            preserveProtectedResponder: false
        ))

        // Live controller guard: an active NSTextView in the same window is preserved
        // across windowDidBecomeKey (e.g. Cmd+Tab back to Adeck while editing search).
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let controller = TerminalController(delegate.ghostty)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.isReleasedWhenClosed = false
        window.setFrame(NSRect(x: 100, y: 100, width: 1000, height: 700), display: true)
        window.orderFront(nil)
        Self.pumpMainRunLoop(seconds: 0.2)

        let surface = try #require(controller.surfaceTree.first)
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        window.contentView?.addSubview(textView)
        defer { textView.removeFromSuperview() }

        window.makeFirstResponder(textView)
        #expect(window.firstResponder === textView)
        controller.restoreTerminalFirstResponderIfAppropriate(for: window)
        #expect(window.firstResponder === textView)

        // When firstResponder falls back to the window itself, restoration targets the surface.
        window.makeFirstResponder(nil)
        #expect(window.firstResponder === window)
        controller.restoreTerminalFirstResponderIfAppropriate(for: window)
        #expect(window.firstResponder === surface)

        // Explicit terminal tab click (preserveProtectedResponder: false) transfers
        // focus from an active NSTextView straight to the terminal surface.
        window.makeFirstResponder(textView)
        #expect(window.firstResponder === textView)
        controller.restoreTerminalFirstResponderIfAppropriate(
            for: window,
            preserveProtectedResponder: false
        )
        #expect(window.firstResponder === surface)

        // If the surface is already firstResponder with a stale focused == false flag
        // while the window is key, explicit restoration re-syncs focus to libghostty.
        window.makeKeyAndOrderFront(nil)
        Self.pumpMainRunLoop(seconds: 0.1)
        window.makeFirstResponder(surface)
        surface.focusDidChange(false)
        #expect(!surface.focused)
        controller.restoreTerminalFirstResponderIfAppropriate(
            for: window,
            preserveProtectedResponder: false
        )
        #expect(window.firstResponder === surface)
        #expect(surface.focused == window.isKeyWindow)

        // If the surface is already firstResponder while controller.focusedSurface
        // is stale/nil, explicit restoration reconciles focusedSurface so
        // syncFocusToSurfaceTree() does not clear surface.focused back to false.
        controller.focusedSurface = nil
        surface.focusDidChange(false)
        controller.restoreTerminalFirstResponderIfAppropriate(
            for: window,
            preserveProtectedResponder: false
        )
        #expect(controller.focusedSurface === surface)
        #expect(surface.focused == window.isKeyWindow)

        // Explicit tab-switch focus marker is consumed once by windowDidBecomeKey
        // so a subsequent passive key event preserves protected input responders.
        window.makeFirstResponder(textView)
        #expect(window.firstResponder === textView)
        controller.markPendingExplicitTabSwitchFocus()
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
        #expect(window.firstResponder === surface)
        Self.pumpMainRunLoop(seconds: 0.05)

        window.makeFirstResponder(textView)
        #expect(window.firstResponder === textView)
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
        #expect(window.firstResponder === textView)
        Self.pumpMainRunLoop(seconds: 0.05)
        #expect(window.firstResponder === textView)
    }

    @Test func explicitTabSwitchPathsRestoreTerminalFocusEndToEnd() throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let controllerA = TerminalController(delegate.ghostty)
        let controllerB = TerminalController(delegate.ghostty)
        let controllerC = TerminalController(delegate.ghostty)
        defer {
            controllerC.close()
            controllerB.close()
            controllerA.close()
        }

        let windowA = try #require(controllerA.window)
        let windowB = try #require(controllerB.window)
        let windowC = try #require(controllerC.window)
        for window in [windowA, windowB, windowC] {
            window.isReleasedWhenClosed = false
            window.setFrame(NSRect(x: 120, y: 120, width: 1000, height: 700), display: true)
        }
        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)
        _ = windowB.addTabbedWindowSafely(windowC, ordered: .above)

        windowA.makeKeyAndOrderFront(nil)
        Self.pumpMainRunLoop(seconds: 0.25)

        let surfaceA = try #require(controllerA.surfaceTree.first)
        let surfaceB = try #require(controllerB.surfaceTree.first)
        let surfaceC = try #require(controllerC.surfaceTree.first)

        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerA, in: windowA)
        Self.pumpMainRunLoop(seconds: 0.1)

        // 1. Non-key makeFirstResponder must not spuriously flip surface.focused
        // to true before the window is key.
        if !windowC.isKeyWindow {
            surfaceC.focusDidChange(false)
            windowC.makeFirstResponder(surfaceC)
            #expect(windowC.firstResponder === surfaceC)
            #expect(!surfaceC.focused)
        }

        // 2. Keyboard shortcut path (`selectTab` / Cmd+Shift+]) transfers focus
        // past a protected NSTextView on the destination tab.
        let textViewB = NSTextView(frame: NSRect(x: 0, y: 0, width: 140, height: 24))
        windowB.contentView?.addSubview(textViewB)
        defer { textViewB.removeFromSuperview() }
        windowB.makeFirstResponder(textViewB)
        #expect(windowB.firstResponder === textViewB)

        windowA.tabGroup?.selectedWindow = windowA
        let switched = controllerA.selectTab(tab: GHOSTTY_GOTO_TAB_NEXT, requireKeyWindow: false)
        #expect(switched)
        windowB.tabGroup?.selectedWindow = windowB
        controllerB.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: windowB))
        Self.pumpMainRunLoop(seconds: 0.1)
        #expect(windowB.firstResponder === surfaceB)

        // Passive windowDidBecomeKey on the already-active tab (e.g. Cmd+Tab
        // back to Adeck) still preserves an active NSTextView.
        windowB.makeFirstResponder(textViewB)
        #expect(windowB.firstResponder === textViewB)
        controllerB.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: windowB))
        Self.pumpMainRunLoop(seconds: 0.1)
        #expect(windowB.firstResponder === textViewB)

        // 3. Native tab-bar / Window-menu sibling switch (`windowDidBecomeKey`
        // activating a different sibling in the same tab group) transfers focus
        // straight onto the destination terminal.
        let textViewC = NSTextView(frame: NSRect(x: 0, y: 0, width: 140, height: 24))
        windowC.contentView?.addSubview(textViewC)
        defer { textViewC.removeFromSuperview() }
        windowC.makeFirstResponder(textViewC)
        #expect(windowC.firstResponder === textViewC)

        windowC.tabGroup?.selectedWindow = windowC
        controllerC.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: windowC))
        Self.pumpMainRunLoop(seconds: 0.1)
        #expect(windowC.firstResponder === surfaceC)

        // 4. Default tab-close fallback: detaching the active tab (`windowC`)
        // preserves explicit tab-switch focus for the surviving sibling (`windowA`)
        // promoted by AppKit even after `activeWindow` became nil.
        let textViewA = NSTextView(frame: NSRect(x: 0, y: 0, width: 140, height: 24))
        windowA.contentView?.addSubview(textViewA)
        defer { textViewA.removeFromSuperview() }
        windowA.makeFirstResponder(textViewA)
        #expect(windowA.firstResponder === textViewA)

        TabGroupChromeCoordinatorRegistry.shared.unregister(window: windowC)
        windowA.tabGroup?.selectedWindow = windowA
        controllerA.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: windowA))
        Self.pumpMainRunLoop(seconds: 0.1)
        #expect(windowA.firstResponder === surfaceA)

        // 5. Deferred / hibernated tab restoration: an empty surfaceTree at
        // `windowDidBecomeKey` time retains `pendingExplicitTabSwitchFocus` so
        // `restoreFocusedSurface(_:)` transfers focus past an NSTextView once
        // the surface materializes.
        let deferredController = TerminalController(delegate.ghostty, withSurfaceTree: .init())
        defer { deferredController.close() }
        let deferredWindow = try #require(deferredController.window)
        deferredWindow.isReleasedWhenClosed = false
        deferredWindow.setFrame(NSRect(x: 140, y: 140, width: 900, height: 600), display: true)
        deferredWindow.makeKeyAndOrderFront(nil)
        Self.pumpMainRunLoop(seconds: 0.1)

        let deferredTextView = NSTextView(frame: NSRect(x: 0, y: 0, width: 140, height: 24))
        deferredWindow.contentView?.addSubview(deferredTextView)
        defer { deferredTextView.removeFromSuperview() }
        deferredWindow.makeFirstResponder(deferredTextView)
        #expect(deferredWindow.firstResponder === deferredTextView)

        deferredController.markPendingExplicitTabSwitchFocus()
        deferredController.windowDidBecomeKey(
            Notification(name: NSWindow.didBecomeKeyNotification, object: deferredWindow)
        )
        Self.pumpMainRunLoop(seconds: 0.05)
        // Flag must still be pending because surfaceTree was empty.
        let app = try #require(delegate.ghostty.app)
        let restoredSurface = Ghostty.SurfaceView(app)
        deferredController.surfaceTree = .init(view: restoredSurface)
        deferredController.restoreFocusedSurface(restoredSurface)
        Self.pumpMainRunLoop(seconds: 0.2)
        if deferredWindow.isKeyWindow {
            #expect(deferredWindow.firstResponder === restoredSurface)
        } else {
            // Even in non-key headless windows, the pending flag must not have
            // been prematurely dropped before restoration had a surface.
            #expect(deferredController.consumePendingExplicitTabSwitchFocus())
        }
    }
}
