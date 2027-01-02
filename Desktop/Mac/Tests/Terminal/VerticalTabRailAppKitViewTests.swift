import AdeckHUD
import AppKit
import SwiftUI
import Testing
@testable import Adeck

@Suite(.serialized)
@MainActor
struct VerticalTabRailAppKitViewTests {
    private func makeTab(title: String, pwd: String) throws -> (NSWindow, TerminalController) {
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
            "root": { "view": { "uuid": "\(UUID().uuidString)", "pwd": "\(pwd)", "title": "\(title)" } }
          }
        }
        """.utf8))
        controller.configurePendingRestoration(state, cachedTitle: title)
        return (window, controller)
    }

    @Test func selectionChangeUsesO1RowUpdateWithoutReloadData() throws {
        let (windowA, controllerA) = try makeTab(title: "Alpha", pwd: "/tmp/proj-a")
        let (windowB, controllerB) = try makeTab(title: "Beta", pwd: "/tmp/proj-a")
        let (windowC, controllerC) = try makeTab(title: "Gamma", pwd: "/tmp/proj-b")
        defer {
            controllerC.close()
            controllerB.close()
            controllerA.close()
        }

        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)
        _ = windowB.addTabbedWindowSafely(windowC, ordered: .above)

        let model = WindowTabsModel(window: windowA)
        defer { model.prepareForWindowClose() }
        model.rebuild(assumingSelected: windowA)

        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let rail = VerticalTabRailAppKitView(model: model, ghostty: delegate.ghostty)
        defer { rail.teardown() }
        rail.frame = CGRect(x: 0, y: 0, width: 240, height: 600)
        rail.layoutSubtreeIfNeeded()

        let reloadsAfterInitial = rail.fullReloadCount
        #expect(reloadsAfterInitial >= 1)
        #expect(rail.rows.count >= 3)

        // Switch selection from A -> B -> C -> A: must use O(1) selection-only path
        // with ZERO full `tableView.reloadData()` calls.
        _ = model.prepareForPresentation(selectedWindow: windowB)
        rail.applyModelUpdate(model.tabs)
        _ = model.prepareForPresentation(selectedWindow: windowC)
        rail.applyModelUpdate(model.tabs)
        _ = model.prepareForPresentation(selectedWindow: windowA)
        rail.applyModelUpdate(model.tabs)

        #expect(rail.fullReloadCount == reloadsAfterInitial)
        #expect(rail.selectionOnlyUpdateCount >= 3)

        // Verify native NSMenu context menus are non-empty for both tab and group rows.
        if let tabRowIndex = rail.rows.firstIndex(where: { $0.tabID != nil }) {
            let menu = rail.contextMenu(forRow: tabRowIndex)
            #expect(menu != nil)
            #expect((menu?.items.count ?? 0) > 3)
        } else {
            Issue.record("Expected at least one tab row in VerticalTabRailAppKitView")
        }

        if let groupRowIndex = rail.rows.firstIndex(where: {
            if case .groupHeader = $0 { return true }
            return false
        }) {
            let groupMenu = rail.contextMenu(forRow: groupRowIndex)
            #expect(groupMenu != nil)
            #expect((groupMenu?.items.count ?? 0) > 0)
        }
    }

    @Test func compactModeRendersOneCompactTilePerTab() throws {
        let (windowA, controllerA) = try makeTab(title: "One", pwd: "/tmp/compact-1")
        let (windowB, controllerB) = try makeTab(title: "Two", pwd: "/tmp/compact-2")
        defer {
            controllerB.close()
            controllerA.close()
        }

        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)

        let model = WindowTabsModel(window: windowA)
        defer { model.prepareForWindowClose() }
        model.rebuild(assumingSelected: windowA)

        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let rail = VerticalTabRailAppKitView(model: model, ghostty: delegate.ghostty)
        defer { rail.teardown() }

        rail.configure(topInset: 0, isExpanded: false, anchorWindow: windowA)
        #expect(rail.rows.count == 2)
        for row in rail.rows {
            if case .compactTab = row {
                // Expected
            } else {
                Issue.record("Expected compactTab rows when rail is collapsed")
            }
        }
    }

    private func findTableView(in view: NSView?) -> NSTableView? {
        guard let view else { return nil }
        if let tv = view as? NSTableView { return tv }
        for sub in view.subviews {
            if let found = findTableView(in: sub) { return found }
        }
        return nil
    }

    @Test func liveNewWindowAndNewTabPopulateLeftRailTable() async throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let c1 = TerminalController.newWindow(delegate.ghostty)
        let w1 = try #require(c1.window)
        w1.isReleasedWhenClosed = false
        defer { c1.close() }

        try await Task.sleep(nanoseconds: 250_000_000)

        let coord = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: w1))
        let c2 = try #require(TerminalController.newTab(delegate.ghostty, from: w1))
        let w2 = try #require(c2.window)
        w2.isReleasedWhenClosed = false
        defer { c2.close() }

        try await Task.sleep(nanoseconds: 250_000_000)

        let coord2 = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: w2))
        #expect(coord === coord2)

        if delegate.ghostty.config.macosWindowTabs == .left {
            let rail = try #require(coord2.currentLeftRailView as? VerticalTabRailAppKitView)
            #expect(rail.model.tabs.count == 2)
            #expect(rail.rows.count >= 3)
            #expect(rail.tableViewRowCount == rail.rows.count)
            let tv = try #require(findTableView(in: rail))
            #expect(tv.accessibilityRows()?.count == rail.rows.count)
            #expect(tv.frame.width <= (tv.enclosingScrollView?.contentSize.width ?? tv.frame.width) + 0.5)
        }
    }

    @Test func sessionRestorePopulatesLeftRailImmediatelyAndClosingFirstTabPreservesSiblings() async throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let stateJSON = """
        {
          "version": 1,
          "windows": [{
            "focusedTabIndex": 1,
            "frame": { "x": 100, "y": 100, "width": 1200, "height": 800 },
            "tabs": [
              { "focusedSurface": "\(UUID().uuidString)", "surfaceTree": { "version": 1, "root": { "view": { "uuid": "\(UUID().uuidString)", "pwd": "/tmp", "title": "Restored-1" } } } },
              { "focusedSurface": "\(UUID().uuidString)", "surfaceTree": { "version": 1, "root": { "view": { "uuid": "\(UUID().uuidString)", "pwd": "/tmp", "title": "Restored-2" } } } },
              { "focusedSurface": "\(UUID().uuidString)", "surfaceTree": { "version": 1, "root": { "view": { "uuid": "\(UUID().uuidString)", "pwd": "/tmp", "title": "Restored-3" } } } }
            ]
          }]
        }
        """
        let beforeWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        #expect(SessionPersistence.restore(delegate.ghostty, from: Data(stateJSON.utf8)))
        try await Task.sleep(nanoseconds: 500_000_000)

        let restoredWindows = NSApp.windows.filter { !beforeWindows.contains(ObjectIdentifier($0)) }
        let selectedWindow = try #require(
            restoredWindows.compactMap { $0.tabGroup?.selectedWindow }.first ?? restoredWindows.first
        )
        let groupWindows = selectedWindow.tabGroup?.windows ?? restoredWindows
        let groupControllers = groupWindows.compactMap { $0.windowController as? TerminalController }
        defer {
            for controller in groupControllers.reversed() {
                controller.close()
            }
        }

        #expect(groupWindows.count == 3)
        let selectedController = try #require(selectedWindow.windowController as? TerminalController)
        let selectedHostView = try #require(selectedController.workspaceHostView)

        // Wait for lazy session restoration on the selected tab to materialize its
        // live surface tree, then verify the center canvas ACTUALLY mounts and sizes
        // the `Ghostty.SurfaceView` (anti-blank-screen regression check).
        for _ in 0..<40 where selectedController.terminalIsRestoring || selectedController.surfaceTree.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        selectedWindow.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 100_000_000)
        selectedWindow.layoutIfNeeded()

        #expect(!selectedController.terminalIsRestoring)
        #expect(!selectedController.surfaceTree.isEmpty)
        #expect(selectedHostView.isUsingPureAppKitCenterFastPath)
        #expect(selectedHostView.activeSplitTreeNSView?.cachedLeafCount == 1)
        let restoredSurface = try #require(selectedController.surfaceTree.first)
        #expect(restoredSurface.window === selectedWindow)
        #expect(!restoredSurface.isHiddenOrHasHiddenAncestor)
        #expect(restoredSurface.frame.width > 200)
        #expect(restoredSurface.frame.height > 200)

        let coord = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: selectedWindow))
        if delegate.ghostty.config.macosWindowTabs == .left {
            let rail = try #require(coord.currentLeftRailView as? VerticalTabRailAppKitView)
            #expect(rail.model.tabs.count == 3)
            #expect(rail.rows.count >= 4)
            #expect(rail.tableViewRowCount == rail.rows.count)
            let tv = try #require(findTableView(in: rail))
            #expect(tv.accessibilityRows()?.count == rail.rows.count)

            // Close the selected tab (index 1) and activate a remaining sibling:
            // the shared TabGroupTabsStore and rail must keep showing the remaining 2 tabs.
            if let survivor = groupWindows.first(where: { $0 !== selectedWindow }),
               let survivorController = survivor.windowController as? TerminalController {
                selectedController.close()
                TabGroupChromeCoordinatorRegistry.shared.activate(controller: survivorController, in: survivor)
                try await Task.sleep(nanoseconds: 150_000_000)

                let survivorCoord = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: survivor))
                let survivorRail = try #require(survivorCoord.currentLeftRailView as? VerticalTabRailAppKitView)
                #expect(survivorRail.model.tabs.count == 2)
                #expect(survivorRail.rows.count >= 3)
                #expect(survivorRail.tableViewRowCount == survivorRail.rows.count)
            }
        }
    }

    @Test func mergingSoloCoordinatorIntoGroupCoordinatorDoesNotTearDownSharedTabsStore() throws {
        let (windowA, controllerA) = try makeTab(title: "Solo-A", pwd: "/tmp/merge-a")
        let (windowB, controllerB) = try makeTab(title: "Solo-B", pwd: "/tmp/merge-b")
        defer {
            controllerB.close()
            controllerA.close()
        }

        // First activate windowA while standalone (creating a solo coordinator & solo store).
        let previousMode = windowA.tabbingMode
        windowA.tabbingMode = .disallowed
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerA, in: windowA)
        windowA.tabbingMode = previousMode

        // Now attach windowB to windowA to form a native tab group, and activate windowB first.
        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerB, in: windowB)

        // Activating windowA now merges its solo coordinator into windowB's group coordinator.
        // The solo coordinator's teardown must NOT unregister windowA or clear the group store.
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerA, in: windowA)

        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let coordA = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: windowA))
        let coordB = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: windowB))
        #expect(coordA === coordB)

        if delegate.ghostty.config.macosWindowTabs == .left {
            let rail = try #require(coordA.currentLeftRailView as? VerticalTabRailAppKitView)
            #expect(rail.model.tabs.count == 2)
            #expect(rail.rows.count >= 3)
            #expect(rail.tableViewRowCount == rail.rows.count)
        }
    }

    @Test func terminalControllerSurvivesWithoutExternalReferenceWhileWindowIsOpen() async throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        weak var weakController: TerminalController?
        weak var weakHostView: TerminalWorkspaceHostView?
        let window: NSWindow = try {
            let controller = TerminalController.newWindow(delegate.ghostty)
            weakController = controller
            weakHostView = controller.workspaceHostView
            return try #require(controller.window)
        }()
        window.isReleasedWhenClosed = false
        defer { weakController?.close() }

        try await Task.sleep(nanoseconds: 300_000_000)

        // Without any local strong reference to TerminalController (ExpiringUndoManager
        // only holds targets weakly), the open window's TerminalWorkspaceHostView must
        // keep the controller alive so window.windowController stays non-nil and the
        // vertical tab rail renders the tab.
        #expect(weakController != nil)
        #expect(window.windowController === weakController)
        if delegate.ghostty.config.macosWindowTabs == .left {
            let coord = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: window))
            let rail = try #require(coord.currentLeftRailView as? VerticalTabRailAppKitView)
            #expect(rail.model.tabs.count >= 1)
            #expect(rail.tableViewRowCount == rail.rows.count)
            #expect(rail.tableViewRowCount >= 2)
        }

        // Closing the window must tear down TerminalWorkspaceHostView and release
        // the host view and controller reference cleanly.
        weakController?.close()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(window.contentView == nil)
        #expect(weakHostView == nil)
    }

    @Test func commitTabAndGroupReordersUpdateNativeTabOrder() throws {
        let (windowA1, controllerA1) = try makeTab(title: "Alpha-1", pwd: "/tmp/reorder-a")
        let (windowA2, controllerA2) = try makeTab(title: "Alpha-2", pwd: "/tmp/reorder-a")
        let (windowB1, controllerB1) = try makeTab(title: "Beta-1", pwd: "/tmp/reorder-b")
        defer {
            controllerB1.close()
            controllerA2.close()
            controllerA1.close()
        }

        _ = windowA1.addTabbedWindowSafely(windowA2, ordered: .above)
        _ = windowA2.addTabbedWindowSafely(windowB1, ordered: .above)

        let model = WindowTabsModel(window: windowA1)
        defer { model.prepareForWindowClose() }
        model.rebuild(assumingSelected: windowA1)

        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let rail = VerticalTabRailAppKitView(model: model, ghostty: delegate.ghostty)
        defer { rail.teardown() }
        rail.frame = CGRect(x: 0, y: 0, width: 220, height: 600)
        rail.layoutSubtreeIfNeeded()

        // 1. Reorder tabs within group A: [Alpha-1, Alpha-2] -> [Alpha-2, Alpha-1]
        let firstGroupID: String? = rail.rows.compactMap {
            if case .groupHeader(let g, _, false, _, _, _, _) = $0 { return g.id }
            return nil
        }.first
        let groupID = try #require(firstGroupID)
        rail.commitTabReorder(tabID: ObjectIdentifier(windowA2), ownerGroupID: groupID, toSlot: 0)
        rail.applyModelUpdate(model.tabs)

        let afterTabReorder = model.tabs.map(\.id)
        #expect(afterTabReorder == [
            ObjectIdentifier(windowA2),
            ObjectIdentifier(windowA1),
            ObjectIdentifier(windowB1),
        ])

        // 2. Reorder selected tab downward within group A: [Alpha-2, Alpha-1] -> [Alpha-1, Alpha-2]
        _ = model.prepareForPresentation(selectedWindow: windowA2)
        rail.applyModelUpdate(model.tabs)
        rail.commitTabReorder(tabID: ObjectIdentifier(windowA2), ownerGroupID: groupID, toSlot: 1)
        rail.applyModelUpdate(model.tabs)

        #expect(model.tabs.map(\.id) == [
            ObjectIdentifier(windowA1),
            ObjectIdentifier(windowA2),
            ObjectIdentifier(windowB1),
        ])

        // 3. Reorder top-level groups: [groupA, groupB] -> [groupB, groupA] -> [groupA, groupB]
        rail.commitCardReorder(sectionIndex: 0, parentGroupIndex: nil, workingOrder: [1, 0])
        rail.applyModelUpdate(model.tabs)

        #expect(model.tabs.map(\.id) == [
            ObjectIdentifier(windowB1),
            ObjectIdentifier(windowA1),
            ObjectIdentifier(windowA2),
        ])

        rail.commitCardReorder(sectionIndex: 0, parentGroupIndex: nil, workingOrder: [1, 0])
        rail.applyModelUpdate(model.tabs)

        #expect(model.tabs.map(\.id) == [
            ObjectIdentifier(windowA1),
            ObjectIdentifier(windowA2),
            ObjectIdentifier(windowB1),
        ])

        // 4. Exercise live drag lifecycle (begin -> update -> finish) for both a tab row
        // and a group card, verifying zero NSImageView snapshots are injected and orders commit.
        let tv = try #require(findTableView(in: rail))
        let alpha2Row = try #require(rail.rows.firstIndex(where: { $0.tabID == ObjectIdentifier(windowA2) }))
        #expect(rail.beginLiveDrag(atRow: alpha2Row, startPoint: .zero))
        #expect(tv.subviews.allSatisfy { !($0 is NSImageView) })
        rail.updateLiveDrag(cursorY: 0, translationY: -36)
        rail.finishLiveDrag(commit: true)
        rail.applyModelUpdate(model.tabs)
        #expect(model.tabs.map(\.id) == [
            ObjectIdentifier(windowA2),
            ObjectIdentifier(windowA1),
            ObjectIdentifier(windowB1),
        ])

        let secondGroupHeaderRow = try #require(rail.rows.lastIndex(where: {
            if case .groupHeader(_, _, false, _, _, _, _) = $0 { return true }
            return false
        }))
        #expect(rail.beginLiveDrag(atRow: secondGroupHeaderRow, startPoint: .zero))
        #expect(tv.subviews.allSatisfy { !($0 is NSImageView) })
        rail.updateLiveDrag(cursorY: 0, translationY: -120)
        rail.finishLiveDrag(commit: true)
        rail.applyModelUpdate(model.tabs)
        #expect(model.tabs.map(\.id) == [
            ObjectIdentifier(windowB1),
            ObjectIdentifier(windowA2),
            ObjectIdentifier(windowA1),
        ])
    }

    @Test func adeckDaemonBotExpandCollapseKeepsProjectsFixedAndSyncsInnerScrollDocument() throws {
        let (windowA, controllerA) = try makeTab(title: "Alpha", pwd: "/tmp/bots-sync")
        defer { controllerA.close() }

        let experimental = ExperimentalFeaturesSettings.shared
        let previousEnabled = experimental.adeckDaemonEnabled
        experimental.adeckDaemonEnabled = true
        defer { experimental.adeckDaemonEnabled = previousEnabled }

        let railStore = AdeckDaemonRailWorkspaceStore.shared
        let adeckDaemonStore = AdeckDaemonStore.shared
        let botID = adeckDaemonStore.sortedBots.first?.id ?? "assistant"
        let wasExpanded = railStore.isBotExpanded(botID)
        let testDisplayKey = "test-display-\(UUID().uuidString)"
        defer {
            railStore.clearBotsSectionHeight(forDisplayKey: testDisplayKey)
            if railStore.isBotExpanded(botID) != wasExpanded {
                railStore.toggleBotExpanded(botID)
            }
        }

        let model = WindowTabsModel(window: windowA)
        defer { model.prepareForWindowClose() }
        model.rebuild(assumingSelected: windowA)

        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let rail = VerticalTabRailAppKitView(model: model, ghostty: delegate.ghostty)
        rail.displayStorageKeyOverrideForTesting = testDisplayKey
        defer { rail.teardown() }

        let hostWindow = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 240, height: 640),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.contentView = rail
        rail.frame = CGRect(x: 0, y: 0, width: 240, height: 640)
        rail.configure(topInset: 0, isExpanded: true, anchorWindow: windowA)
        hostWindow.layoutIfNeeded()
        defer { hostWindow.close() }

        // Start collapsed for `botID`
        if railStore.isBotExpanded(botID) {
            railStore.toggleBotExpanded(botID)
            hostWindow.layoutIfNeeded()
        }

        let headerH = rail.adeckDaemonHeaderFrame.height
        let collapsedTotalH = rail.adeckDaemonSectionTotalHeight
        let collapsedScrollH = rail.adeckDaemonScrollViewFrame.height
        let collapsedProjectsY = rail.projectsHeaderFrame.minY
        let saHost = try #require(rail.adeckDaemonHostViewForTesting)
        let collapsedHostH = saHost.frame.height
        #expect(headerH > 24)
        #expect(abs(rail.adeckDaemonScrollViewFrame.minY - headerH) <= 1)
        #expect(abs(collapsedTotalH - (headerH + collapsedScrollH)) <= 1)
        #expect(abs(collapsedProjectsY - (collapsedTotalH + 1)) <= 1)

        // Expand bot: the outer Bots section height & Projects header position MUST NOT
        // jump or move at all; only the inner scroll document grows in the same pass.
        railStore.toggleBotExpanded(botID)
        hostWindow.layoutIfNeeded()

        #expect(abs(rail.adeckDaemonHeaderFrame.minY) <= 0.5)
        #expect(abs(rail.adeckDaemonSectionTotalHeight - collapsedTotalH) <= 0.5)
        #expect(abs(rail.adeckDaemonScrollViewFrame.height - collapsedScrollH) <= 0.5)
        #expect(abs(rail.projectsHeaderFrame.minY - collapsedProjectsY) <= 0.5)
        #expect(saHost.frame.height > collapsedHostH + 15)

        // Collapse bot back: outer height & Projects header still stay completely fixed,
        // while the inner scroll document shrinks cleanly back to the collapsed height.
        railStore.toggleBotExpanded(botID)
        hostWindow.layoutIfNeeded()

        #expect(abs(rail.adeckDaemonSectionTotalHeight - collapsedTotalH) <= 0.5)
        #expect(abs(rail.projectsHeaderFrame.minY - collapsedProjectsY) <= 0.5)
        #expect(abs(saHost.frame.height - collapsedHostH) <= 1)
    }

    @Test func adeckDaemonBotAnimatedExpandCollapseSyncsScrollDocumentAfterAnimation() async throws {
        let (windowA, controllerA) = try makeTab(title: "Alpha", pwd: "/tmp/bots-anim")
        defer { controllerA.close() }

        let experimental = ExperimentalFeaturesSettings.shared
        let previousEnabled = experimental.adeckDaemonEnabled
        experimental.adeckDaemonEnabled = true
        defer { experimental.adeckDaemonEnabled = previousEnabled }

        let railStore = AdeckDaemonRailWorkspaceStore.shared
        let adeckDaemonStore = AdeckDaemonStore.shared
        let botID = adeckDaemonStore.sortedBots.first?.id ?? "assistant"
        let wasExpanded = railStore.isBotExpanded(botID)
        let testDisplayKey = "test-display-anim-\(UUID().uuidString)"
        defer {
            railStore.clearBotsSectionHeight(forDisplayKey: testDisplayKey)
            if railStore.isBotExpanded(botID) != wasExpanded {
                railStore.toggleBotExpanded(botID)
            }
        }

        let model = WindowTabsModel(window: windowA)
        defer { model.prepareForWindowClose() }
        model.rebuild(assumingSelected: windowA)

        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let rail = VerticalTabRailAppKitView(model: model, ghostty: delegate.ghostty)
        rail.displayStorageKeyOverrideForTesting = testDisplayKey
        defer { rail.teardown() }

        let hostWindow = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 240, height: 640),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.contentView = rail
        rail.frame = CGRect(x: 0, y: 0, width: 240, height: 640)
        rail.configure(topInset: 0, isExpanded: true, anchorWindow: windowA)
        hostWindow.orderBack(nil)
        hostWindow.layoutIfNeeded()
        defer { hostWindow.close() }

        if railStore.isBotExpanded(botID) {
            railStore.toggleBotExpanded(botID)
            hostWindow.layoutIfNeeded()
        }

        let collapsedTotalH = rail.adeckDaemonSectionTotalHeight
        let collapsedProjectsY = rail.projectsHeaderFrame.minY
        let saHost = try #require(rail.adeckDaemonHostViewForTesting)
        let collapsedHostH = saHost.frame.height
        #expect(saHost.clipsToBounds == false)
        #expect(saHost.layer?.masksToBounds == false)

        // Expand with the live disclosure animation and let the animation complete
        // without manually forcing layout — the hosting view must sync scroll height on its own.
        withAnimation(AdeckDaemonBotDisclosureMotion.animation(reduceMotion: false)) {
            railStore.toggleBotExpanded(botID)
        }
        try await Task.sleep(for: .milliseconds(260))

        #expect(abs(rail.adeckDaemonSectionTotalHeight - collapsedTotalH) <= 0.5)
        #expect(abs(rail.projectsHeaderFrame.minY - collapsedProjectsY) <= 0.5)
        #expect(saHost.frame.height > collapsedHostH + 15)

        // Collapse with the live disclosure animation and verify clean automatic return to collapsed height.
        withAnimation(AdeckDaemonBotDisclosureMotion.animation(reduceMotion: false)) {
            railStore.toggleBotExpanded(botID)
        }
        try await Task.sleep(for: .milliseconds(260))

        #expect(abs(rail.adeckDaemonSectionTotalHeight - collapsedTotalH) <= 0.5)
        #expect(abs(rail.projectsHeaderFrame.minY - collapsedProjectsY) <= 0.5)
        #expect(abs(saHost.frame.height - collapsedHostH) <= 1)
    }

    @Test func adeckDaemonBotsDividerDragClampsAndPersistsPerDisplay() throws {
        let (windowA, controllerA) = try makeTab(title: "Alpha", pwd: "/tmp/bots-drag")
        defer { controllerA.close() }

        let experimental = ExperimentalFeaturesSettings.shared
        let previousEnabled = experimental.adeckDaemonEnabled
        experimental.adeckDaemonEnabled = true
        defer { experimental.adeckDaemonEnabled = previousEnabled }

        let railStore = AdeckDaemonRailWorkspaceStore.shared
        let displayA = "test-display-a-\(UUID().uuidString)"
        let displayB = "test-display-b-\(UUID().uuidString)"
        defer {
            railStore.clearBotsSectionHeight(forDisplayKey: displayA)
            railStore.clearBotsSectionHeight(forDisplayKey: displayB)
        }

        let model = WindowTabsModel(window: windowA)
        defer { model.prepareForWindowClose() }
        model.rebuild(assumingSelected: windowA)

        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let rail = VerticalTabRailAppKitView(model: model, ghostty: delegate.ghostty)
        rail.displayStorageKeyOverrideForTesting = displayA
        defer { rail.teardown() }

        let hostWindow = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 240, height: 760),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.contentView = rail
        rail.frame = CGRect(x: 0, y: 0, width: 240, height: 760)
        rail.configure(topInset: 0, isExpanded: true, anchorWindow: windowA)
        hostWindow.layoutIfNeeded()
        defer { hostWindow.close() }

        let defaultHeightA = rail.adeckDaemonSectionTotalHeight
        let headerH = rail.adeckDaemonHeaderFrame.height
        let botCount = AdeckDaemonStore.shared.sortedBots.count
        let expectedMinH = headerH + AdeckDaemonBotsSectionLayout.collapsedListHeight(botCount: botCount)

        // Drag far upward: must clamp strictly at the all-collapsed height floor.
        rail.simulateBotsDividerDrag(deltaY: -500)
        #expect(abs(rail.adeckDaemonSectionTotalHeight - expectedMinH) <= 1)
        #expect(railStore.savedBotsSectionHeight(forDisplayKey: displayA) == rail.adeckDaemonSectionTotalHeight)

        // Double-click at minimum height: jumps back to default expanded height.
        rail.simulateBotsDividerDoubleClick()
        #expect(abs(rail.adeckDaemonSectionTotalHeight - defaultHeightA) <= 1)

        // Drag downward to a custom height on Display A and verify persistence.
        rail.simulateBotsDividerDrag(deltaY: 95)
        let customHeightA = rail.adeckDaemonSectionTotalHeight
        #expect(customHeightA > defaultHeightA + 80)
        #expect(railStore.savedBotsSectionHeight(forDisplayKey: displayA) == customHeightA)

        // Move to unconfigured Display B: must use Display B's computed default, not Display A's value.
        rail.displayStorageKeyOverrideForTesting = displayB
        hostWindow.layoutIfNeeded()
        #expect(railStore.savedBotsSectionHeight(forDisplayKey: displayB) == nil)
        #expect(abs(rail.adeckDaemonSectionTotalHeight - defaultHeightA) <= 1)

        // Customize Display B independently, then switch back to Display A.
        rail.simulateBotsDividerDrag(deltaY: 40)
        let customHeightB = rail.adeckDaemonSectionTotalHeight
        #expect(abs(customHeightB - customHeightA) > 30)

        rail.displayStorageKeyOverrideForTesting = displayA
        hostWindow.layoutIfNeeded()
        #expect(abs(rail.adeckDaemonSectionTotalHeight - customHeightA) <= 0.5)

        // Shrink window vertically: height temporarily clamps to preserve Projects space,
        // then restores Display A's exact saved height when the window grows back.
        rail.frame = CGRect(x: 0, y: 0, width: 240, height: 420)
        hostWindow.layoutIfNeeded()
        #expect(rail.adeckDaemonSectionTotalHeight < customHeightA)
        #expect(railStore.savedBotsSectionHeight(forDisplayKey: displayA) == customHeightA)

        rail.frame = CGRect(x: 0, y: 0, width: 240, height: 760)
        hostWindow.layoutIfNeeded()
        #expect(abs(rail.adeckDaemonSectionTotalHeight - customHeightA) <= 0.5)
    }

    @Test func adeckDaemonBotsSectionLayoutBoundsAndPerDisplayStore() throws {
        // Pure layout math: Projects always keeps at least 140pt even when many bots exist.
        let crowded = AdeckDaemonBotsSectionLayout.computeBounds(
            availableHeight: 460,
            headerHeight: 35,
            botCount: 15
        )
        #expect(crowded.maxHeight == 320)
        #expect(crowded.minHeight == 320)
        #expect(crowded.allCollapsedHeight > 450)
        #expect(crowded.defaultHeight == 320)

        // Normal sidebar: min == allCollapsed, default == max(allCollapsed, min(300, 38%)).
        let normal = AdeckDaemonBotsSectionLayout.computeBounds(
            availableHeight: 800,
            headerHeight: 35,
            botCount: 3
        )
        #expect(normal.allCollapsedHeight == 35 + AdeckDaemonBotsSectionLayout.collapsedListHeight(botCount: 3))
        #expect(normal.minHeight == normal.allCollapsedHeight)
        #expect(normal.defaultHeight == 300)
        #expect(AdeckDaemonBotsSectionLayout.doubleClickTargetHeight(currentHeight: 420, bounds: normal) == normal.minHeight)
        #expect(AdeckDaemonBotsSectionLayout.doubleClickTargetHeight(currentHeight: normal.minHeight, bounds: normal) == normal.defaultHeight)

        // Isolated UserDefaults persistence round-trip per display key.
        let suiteName = "adeck.bots.height.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store1 = AdeckDaemonRailWorkspaceStore(defaults: defaults)
        store1.setBotsSectionHeight(248.4, forDisplayKey: "uuid:DISPLAY-1")
        store1.setBotsSectionHeight(412.2, forDisplayKey: "uuid:DISPLAY-2")

        let store2 = AdeckDaemonRailWorkspaceStore(defaults: defaults)
        #expect(store2.savedBotsSectionHeight(forDisplayKey: "uuid:DISPLAY-1") == 248.5)
        #expect(store2.savedBotsSectionHeight(forDisplayKey: "uuid:DISPLAY-2") == 412.0)
        #expect(store2.savedBotsSectionHeight(forDisplayKey: "uuid:DISPLAY-3") == nil)
    }

    @Test func tabRowTitleRemainsDynamicLightTextInDarkModeAfterSpinnerTick() throws {
        let (windowA, controllerA) = try makeTab(title: "Sidebar UI Jumping", pwd: "/tmp/adeck")
        defer { controllerA.close() }

        let tab = WindowTabsModel.Tab(
            id: ObjectIdentifier(windowA),
            title: "Sidebar UI Jumping",
            surfaceTitles: [],
            isSelected: true,
            hasBell: false,
            hasAgentAttention: false,
            tabColor: .none,
            window: windowA,
            pwd: "/tmp/adeck",
            hasDeferredSurfaces: false,
            isHibernated: false,
            sshConnectionState: .local,
            remotePromptDirectory: nil,
            agentSessionTitle: "Sidebar UI Jumping",
            agentExecutionStatus: .working
        )

        // Configure cell while detached from any window (default Aqua appearance),
        // then attach it to a Dark Mode window and tick the working spinner outside
        // a drawing pass (where NSAppearance.currentDrawing() defaults to Aqua).
        let cell = VerticalTabRowCellView(identifier: NSUserInterfaceItemIdentifier("TestTabRowCell"))
        cell.configure(
            tab: tab,
            groupColor: nil,
            shortcutHint: nil,
            isIndented: true,
            isSubGroup: false,
            isSelected: true,
            isHovered: false,
            insets: VerticalTabRailAppKitView.RowInsets(),
            spinnerFrameIndex: 0,
            onClose: {}
        )

        let darkWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 60),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        darkWindow.isReleasedWhenClosed = false
        darkWindow.appearance = NSAppearance(named: .darkAqua)
        darkWindow.contentView = cell
        defer { darkWindow.close() }

        // Simulate a timer tick updating the working spinner glyph outside a draw pass.
        cell.updateWorkingSpinnerFrame(1)

        let attr = cell.titleAttributedStringForTesting
        #expect(attr.length > 0)
        var resolvedBrightness: CGFloat = 0
        darkWindow.effectiveAppearance.performAsCurrentDrawingAppearance {
            if let color = attr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
               let srgb = color.usingColorSpace(.sRGB) {
                resolvedBrightness = (srgb.redComponent + srgb.greenComponent + srgb.blueComponent) / 3.0
            }
        }
        // In Dark Mode, selected `.labelColor` must resolve to light text, never baked Light Mode black.
        #expect(resolvedBrightness > 0.7)
    }

    @Test
    func splitTitleLayoutCapsNonFocusedSegmentsAndPrioritizesFocusedPane() {
        // 2-pane split where left pane is unfocused (very long path) and right pane is focused.
        let rect = CGRect(x: 8, y: 6, width: 220, height: 16)
        let twoPane = AppKitSplitTitleLayout.computeFrames(
            availableRect: rect,
            segments: [
                .init(naturalWidth: 195, isFocused: false),
                .init(naturalWidth: 180, isFocused: true),
            ],
            separatorWidth: 6
        )
        #expect(twoPane.segmentFrames.count == 2)
        #expect(twoPane.separatorFrames.count == 1)
        // Non-focused pane is capped at SwiftUI's 52..72pt range, giving focused right pane the bulk of the row.
        #expect(twoPane.segmentFrames[0].width == 52)
        #expect(twoPane.segmentFrames[1].width == 156)
        #expect(twoPane.segmentFrames[1].width > twoPane.segmentFrames[0].width)

        // When focused pane is shorter than its room, non-focused pane expands only up to 72pt max.
        let shortFocused = AppKitSplitTitleLayout.computeFrames(
            availableRect: rect,
            segments: [
                .init(naturalWidth: 90, isFocused: true),
                .init(naturalWidth: 195, isFocused: false),
            ],
            separatorWidth: 6
        )
        #expect(shortFocused.segmentFrames[0].width == 90)
        #expect(shortFocused.segmentFrames[1].width == 72)

        // 3-pane split caps non-focused panes to SwiftUI's 20..42pt range while focused pane gets remaining width.
        let threePane = AppKitSplitTitleLayout.computeFrames(
            availableRect: rect,
            segments: [
                .init(naturalWidth: 160, isFocused: false),
                .init(naturalWidth: 160, isFocused: false),
                .init(naturalWidth: 160, isFocused: true),
            ],
            separatorWidth: 6
        )
        #expect(threePane.segmentFrames.count == 3)
        #expect(threePane.separatorFrames.count == 2)
        #expect(threePane.segmentFrames[0].width == 20)
        #expect(threePane.segmentFrames[1].width == 20)
        #expect(threePane.segmentFrames[2].width == 156)
    }

    @Test func tabTitleAndStatusUpdatesAvoidTableViewReloadData() throws {
        let (windowA, controllerA) = try makeTab(title: "Alpha", pwd: "/tmp/proj-reload-a")
        let (windowB, controllerB) = try makeTab(title: "Beta", pwd: "/tmp/proj-reload-a")
        defer {
            controllerB.close()
            controllerA.close()
        }

        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)

        let model = WindowTabsModel(window: windowA)
        defer { model.prepareForWindowClose() }
        model.rebuild(assumingSelected: windowA)

        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let rail = VerticalTabRailAppKitView(model: model, ghostty: delegate.ghostty)
        defer { rail.teardown() }
        rail.frame = CGRect(x: 0, y: 0, width: 240, height: 600)
        rail.layoutSubtreeIfNeeded()

        let reloadsAfterInitial = rail.fullReloadCount
        #expect(reloadsAfterInitial == 1)
        let initialRowCount = rail.tableViewRowCount
        #expect(initialRowCount == rail.rows.count)

        // Simulate rapid Agent title/status updates across identical tab topology:
        // must update realized cells in place with ZERO `tableView.reloadData()` calls.
        for step in 1...10 {
            windowA.title = "Alpha step \(step)"
            model.rebuild(assumingSelected: windowA)
            rail.applyModelUpdate(model.tabs)
        }

        #expect(rail.fullReloadCount == reloadsAfterInitial)
        #expect(rail.inPlaceRowUpdateCount >= 10)
        #expect(rail.tableViewRowCount == rail.rows.count)
    }

    @Test func structuralTabAddAndRemoveAvoidTableViewReloadData() throws {
        let (windowA, controllerA) = try makeTab(title: "Alpha", pwd: "/tmp/proj-diff-a")
        let (windowB, controllerB) = try makeTab(title: "Beta", pwd: "/tmp/proj-diff-a")
        let (windowC, controllerC) = try makeTab(title: "Gamma", pwd: "/tmp/proj-diff-b")
        defer {
            controllerC.close()
            controllerB.close()
            controllerA.close()
        }

        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)

        let model = WindowTabsModel(window: windowA)
        defer { model.prepareForWindowClose() }
        model.rebuild(assumingSelected: windowA)

        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let rail = VerticalTabRailAppKitView(model: model, ghostty: delegate.ghostty)
        defer { rail.teardown() }
        rail.frame = CGRect(x: 0, y: 0, width: 240, height: 600)
        rail.layoutSubtreeIfNeeded()

        let reloadsAfterInitial = rail.fullReloadCount
        let initialRows = rail.rows.count

        // Add a third tab in a new group: must apply incremental row diff without `reloadData()`.
        _ = windowB.addTabbedWindowSafely(windowC, ordered: .above)
        model.rebuild(assumingSelected: windowA)
        rail.applyModelUpdate(model.tabs)

        #expect(rail.fullReloadCount == reloadsAfterInitial)
        #expect(rail.structuralDiffUpdateCount >= 1)
        #expect(rail.rows.count > initialRows)
        #expect(rail.tableViewRowCount == rail.rows.count)

        // Toggle compact <-> expanded: also applies structural diff without `reloadData()`.
        rail.configure(topInset: 0, isExpanded: false, anchorWindow: windowA)
        #expect(rail.fullReloadCount == reloadsAfterInitial)
        #expect(rail.tableViewRowCount == rail.rows.count)

        rail.configure(topInset: 0, isExpanded: true, anchorWindow: windowA)
        #expect(rail.fullReloadCount == reloadsAfterInitial)
        #expect(rail.tableViewRowCount == rail.rows.count)
    }

    @Test func treeGuideAlignmentLiveWidthAndProjectGroupCollapseStayIncremental() async throws {
        let originalWidth = SidebarAppearanceSettings.treeGuideWidth()
        let savedCollapsed = TabGroupCollapseStore.shared.collapsedGroupIDs
        defer {
            SidebarAppearanceSettings.setTreeGuideWidth(originalWidth)
            for id in TabGroupCollapseStore.shared.collapsedGroupIDs {
                TabGroupCollapseStore.shared.setCollapsed(false, for: id)
            }
            for id in savedCollapsed {
                TabGroupCollapseStore.shared.setCollapsed(true, for: id)
            }
        }

        SidebarAppearanceSettings.setTreeGuideWidth(1.5)

        let (windowA, controllerA) = try makeTab(title: "Alpha", pwd: "/tmp/proj-tree-a")
        let (windowB, controllerB) = try makeTab(title: "Beta", pwd: "/tmp/proj-tree-a")
        let (windowC, controllerC) = try makeTab(title: "Gamma", pwd: "/tmp/proj-tree-b")
        defer {
            controllerC.close()
            controllerB.close()
            controllerA.close()
        }

        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)
        _ = windowB.addTabbedWindowSafely(windowC, ordered: .above)

        let model = WindowTabsModel(window: windowA)
        defer { model.prepareForWindowClose() }
        model.rebuild(assumingSelected: windowA)

        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let rail = VerticalTabRailAppKitView(model: model, ghostty: delegate.ghostty)
        defer { rail.teardown() }
        rail.frame = CGRect(x: 0, y: 0, width: 220, height: 600)
        rail.layoutSubtreeIfNeeded()

        let reloadsAfterInitial = rail.fullReloadCount
        let guides = rail.treeGuideSpansForTesting
        #expect(guides.count == 2)
        // Top-level project guide lines must align pixel-for-pixel with Bots' disclosure chevron (8 + 6 + 6 = 20pt).
        #expect(guides.allSatisfy { abs($0.centerX - 20.0) < 0.01 })
        #expect(guides.filter(\.isActive).count == 1)
        #expect(rail.treeGuideLineWidthForTesting == 1.5)

        // Live width updates propagate immediately without reloading rows.
        SidebarAppearanceSettings.setTreeGuideWidth(2.5)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(rail.treeGuideLineWidthForTesting == 2.5)
        #expect(rail.fullReloadCount == reloadsAfterInitial)

        // Switching selection to project B flips active tree guide without reloading rows.
        _ = model.prepareForPresentation(selectedWindow: windowC)
        rail.applyModelUpdate(model.tabs)
        #expect(rail.fullReloadCount == reloadsAfterInitial)
        let updatedGuides = rail.treeGuideSpansForTesting
        #expect(updatedGuides.count == 2)
        #expect(updatedGuides[0].isActive == false)
        #expect(updatedGuides[1].isActive == true)

        // Collapsing project A hides its 2 child rows & guide line via incremental diff (zero `reloadData()`).
        let firstGroupID = try #require(updatedGuides.first?.groupID)
        let rowCountBeforeCollapse = rail.rows.count
        TabGroupCollapseStore.shared.setCollapsed(true, for: firstGroupID)
        try await Task.sleep(nanoseconds: 60_000_000)
        #expect(rail.rows.count == rowCountBeforeCollapse - 2)
        #expect(rail.treeGuideSpansForTesting.count == 1)
        #expect(rail.fullReloadCount == reloadsAfterInitial)

        // Expanding restores child rows & guide line incrementally.
        TabGroupCollapseStore.shared.setCollapsed(false, for: firstGroupID)
        try await Task.sleep(nanoseconds: 60_000_000)
        #expect(rail.rows.count == rowCountBeforeCollapse)
        #expect(rail.treeGuideSpansForTesting.count == 2)
        #expect(rail.fullReloadCount == reloadsAfterInitial)
    }

    @Test func collapsingGroupRenumbersVisibleShortcutBadgesAndUpdatesHeaderHint() async throws {
        let savedAutoGroup = UserDefaults.standard.object(forKey: verticalTabRailAutoGroupKey)
        let savedCollapsed = TabGroupCollapseStore.shared.collapsedGroupIDs
        UserDefaults.standard.set(true, forKey: verticalTabRailAutoGroupKey)
        for id in TabGroupCollapseStore.shared.collapsedGroupIDs {
            TabGroupCollapseStore.shared.setCollapsed(false, for: id)
        }
        defer {
            if let savedAutoGroup {
                UserDefaults.standard.set(savedAutoGroup, forKey: verticalTabRailAutoGroupKey)
            } else {
                UserDefaults.standard.removeObject(forKey: verticalTabRailAutoGroupKey)
            }
            for id in TabGroupCollapseStore.shared.collapsedGroupIDs {
                TabGroupCollapseStore.shared.setCollapsed(false, for: id)
            }
            for id in savedCollapsed {
                TabGroupCollapseStore.shared.setCollapsed(true, for: id)
            }
        }

        let (windowA, controllerA) = try makeTab(title: "Alpha", pwd: "/tmp/proj-badge-a")
        let (windowB1, controllerB1) = try makeTab(title: "Beta1", pwd: "/tmp/proj-badge-b")
        let (windowB2, controllerB2) = try makeTab(title: "Beta2", pwd: "/tmp/proj-badge-b")
        let (windowC, controllerC) = try makeTab(title: "Gamma", pwd: "/tmp/proj-badge-c")
        defer {
            controllerC.close()
            controllerB2.close()
            controllerB1.close()
            controllerA.close()
        }

        _ = windowA.addTabbedWindowSafely(windowB1, ordered: .above)
        _ = windowB1.addTabbedWindowSafely(windowB2, ordered: .above)
        _ = windowB2.addTabbedWindowSafely(windowC, ordered: .above)

        let model = WindowTabsModel(window: windowA)
        defer { model.prepareForWindowClose() }
        model.rebuild(assumingSelected: windowA)

        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let rail = VerticalTabRailAppKitView(model: model, ghostty: delegate.ghostty)
        defer { rail.teardown() }
        rail.frame = CGRect(x: 0, y: 0, width: 220, height: 600)
        rail.layoutSubtreeIfNeeded()

        let scope = CommandKeyMonitor.keyScope(for: windowA)
        func tabShortcutHints() -> [(ObjectIdentifier, String?)] {
            rail.rows.compactMap { row in
                guard case let .tab(tab, _, shortcutHint, _, _, _, _) = row else { return nil }
                return (tab.id, shortcutHint)
            }
        }

        rail.updateVisibleShortcutBadges(isCommandHeldOverride: true, activeKeyScopeOverride: scope)
        let initialHints = tabShortcutHints()
        #expect(initialHints.count == 4)
        #expect(initialHints[0].0 == ObjectIdentifier(windowA))
        #expect(initialHints[3].0 == ObjectIdentifier(windowC))
        let hint1 = initialHints[0].1
        let hint2 = initialHints[1].1
        let hint4 = initialHints[3].1
        #expect(hint1 != nil)
        #expect(hint2 != nil)
        #expect(hint4 != nil)
        #expect(hint2 != hint4)
        #expect(!rail.projectsShortcutBadgeTextForTesting.isEmpty)

        // Collapse middle group B: Gamma (windowC) must now receive hint2 (⌘2)
        // rather than hint4 (⌘4).
        let groupBID = VerticalTabRail.groupID(host: nil, path: "/tmp/proj-badge-b")
        let groupCID = VerticalTabRail.groupID(host: nil, path: "/tmp/proj-badge-c")
        TabGroupCollapseStore.shared.setCollapsed(true, for: groupBID)
        try await Task.sleep(nanoseconds: 60_000_000)
        rail.updateVisibleShortcutBadges(isCommandHeldOverride: true, activeKeyScopeOverride: scope)

        let afterCollapseB = tabShortcutHints()
        #expect(afterCollapseB.map(\.0) == [ObjectIdentifier(windowA), ObjectIdentifier(windowC)])
        #expect(afterCollapseB[0].1 == hint1)
        #expect(afterCollapseB[1].1 == hint2)
        #expect(!rail.projectsShortcutBadgeTextForTesting.isEmpty)

        // Collapse group C as well so only the selected windowA remains visible:
        // the Projects tab-cycling badge must hide because no other visible tab exists.
        TabGroupCollapseStore.shared.setCollapsed(true, for: groupCID)
        try await Task.sleep(nanoseconds: 60_000_000)
        rail.updateVisibleShortcutBadges(isCommandHeldOverride: true, activeKeyScopeOverride: scope)

        let afterCollapseC = tabShortcutHints()
        #expect(afterCollapseC.map(\.0) == [ObjectIdentifier(windowA)])
        #expect(afterCollapseC[0].1 == hint1)
        #expect(rail.projectsShortcutBadgeTextForTesting.isEmpty)
    }
}
