import AppKit
import Combine
import GhosttyKit
import Testing
@testable import Adeck

@Suite(.serialized)
@MainActor
struct TabGroupTabsStoreTests {
    private func makeLiveTabWindow(title: String = "Terminal") throws -> (NSWindow, TerminalController) {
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
        return (window, controller)
    }

    @Test func tabSwitchUsesSelectionOnlyFastPathWithoutFullRebuild() throws {
        TabSwitchProfiler.shared.reset()
        let (windowA, controllerA) = try makeLiveTabWindow(title: "TabA")
        let (windowB, controllerB) = try makeLiveTabWindow(title: "TabB")
        defer {
            controllerB.close()
            controllerA.close()
        }

        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)

        let modelA = try #require(controllerA.tabsModel)
        let modelB = try #require(controllerB.tabsModel)

        modelA.rebuild(assumingSelected: windowA)
        let storeA = try #require(modelA.sharedStore)
        let initialRebuilds = TabSwitchProfiler.shared.totalFullRebuilds

        // Calling prepareForPresentation on Tab B should share the exact same store
        // and perform an O(1) selection-only update (zero full rebuilds).
        let changed = modelB.prepareForPresentation(selectedWindow: windowB)
        let storeB = try #require(modelB.sharedStore)
        #expect(storeA === storeB)
        #expect(changed)
        #expect(TabSwitchProfiler.shared.totalFullRebuilds == initialRebuilds)
        #expect(TabSwitchProfiler.shared.totalSelectionOnlyUpdates >= 1)
        #expect(modelB.tabs.first(where: { $0.window === windowB })?.isSelected == true)
        #expect(modelB.tabs.first(where: { $0.window === windowA })?.isSelected == false)

        // Calling prepareForPresentation a second time for the same target (mirroring
        // `select(_:)` immediately followed by `windowDidBecomeKey`) is a complete no-op.
        let selectionUpdatesBefore = TabSwitchProfiler.shared.totalSelectionOnlyUpdates
        let changedAgain = modelB.prepareForPresentation(selectedWindow: windowB)
        #expect(!changedAgain)
        #expect(TabSwitchProfiler.shared.totalFullRebuilds == initialRebuilds)
        #expect(TabSwitchProfiler.shared.totalSelectionOnlyUpdates == selectionUpdatesBefore)
    }

    @Test func profilerRecordsSwitchDurationAndPercentiles() {
        TabSwitchProfiler.shared.reset()
        let dummy = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        dummy.isReleasedWhenClosed = false
        let id = ObjectIdentifier(dummy)

        TabSwitchProfiler.shared.beginSwitch(source: .railClick, targetWindowID: id)
        TabSwitchProfiler.shared.recordChromeReparent(durationMs: 0.15)
        TabSwitchProfiler.shared.finishIfMatching(windowID: id)

        #expect(TabSwitchProfiler.shared.samples.count == 1)
        #expect(TabSwitchProfiler.shared.samples[0].source == .railClick)
        #expect(TabSwitchProfiler.shared.samples[0].rebuildCount == 0)
        #expect(TabSwitchProfiler.shared.samples[0].chromeReparentMs == 0.15)
        #expect(TabSwitchProfiler.shared.p50DurationMs != nil)
        #expect(TabSwitchProfiler.shared.p95DurationMs != nil)
    }

    @Test func twentyFiveTabRapidSwitchStressKeepsZeroFullRebuildsAndLowLatency() throws {
        TabSwitchProfiler.shared.reset()
        let tabCount = 25
        var tabs: [(NSWindow, TerminalController)] = []
        tabs.reserveCapacity(tabCount)
        for i in 0..<tabCount {
            tabs.append(try makeLiveTabWindow(title: "StressTab-\(i)"))
        }
        defer {
            for (_, controller) in tabs.reversed() {
                controller.close()
            }
        }

        // Stack all 25 tabs into one native NSWindowTabGroup.
        for i in 1..<tabCount {
            _ = tabs[i - 1].0.addTabbedWindowSafely(tabs[i].0, ordered: .above)
        }

        let firstWindow = tabs[0].0
        let firstController = tabs[0].1
        let model0 = try #require(firstController.tabsModel)
        model0.rebuild(assumingSelected: firstWindow)
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: firstController, in: firstWindow)

        let coord = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: firstWindow))
        let railView = coord.currentLeftRailView as? VerticalTabRailAppKitView
        railView?.frame = CGRect(x: 0, y: 0, width: 240, height: 700)
        railView?.layoutSubtreeIfNeeded()

        let rebuildsBaseline = TabSwitchProfiler.shared.totalFullRebuilds
        let railReloadsBaseline = railView?.fullReloadCount ?? 0

        // Perform 50 rapid tab switches across all 25 tabs.
        for step in 1...50 {
            let idx = (step * 7) % tabCount
            let (targetWindow, targetController) = tabs[idx]
            let targetID = ObjectIdentifier(targetWindow)
            TabSwitchProfiler.shared.beginSwitch(source: .railClick, targetWindowID: targetID)
            _ = targetController.tabsModel?.prepareForPresentation(selectedWindow: targetWindow)
            TabGroupChromeCoordinatorRegistry.shared.activate(controller: targetController, in: targetWindow)
            TabSwitchProfiler.shared.finishIfMatching(windowID: targetID)
        }

        #expect(TabSwitchProfiler.shared.totalFullRebuilds == rebuildsBaseline)
        if let railView {
            #expect(railView.fullReloadCount == railReloadsBaseline)
        }
        let p95 = try #require(TabSwitchProfiler.shared.p95DurationMs)
        #expect(p95 < 15.0)
    }

    @Test func visualOrderedWindowsFollowsGroupedOrderAcrossUnsubscribedTabModels() throws {
        let savedAutoGroup = UserDefaults.standard.object(forKey: verticalTabRailAutoGroupKey)
        UserDefaults.standard.set(true, forKey: verticalTabRailAutoGroupKey)
        defer {
            if let savedAutoGroup {
                UserDefaults.standard.set(savedAutoGroup, forKey: verticalTabRailAutoGroupKey)
            } else {
                UserDefaults.standard.removeObject(forKey: verticalTabRailAutoGroupKey)
            }
        }

        // Create three tabs whose raw creation order interleaves ProjA and ProjB:
        // Raw tabGroup.windows: [A1 (ProjA), B1 (ProjB), A2 (ProjA)]
        // Visual grouped order: [A1 (ProjA), A2 (ProjA), B1 (ProjB)]
        let (windowA1, controllerA1) = try makeLiveTabWindow(title: "ProjA")
        let (windowB1, controllerB1) = try makeLiveTabWindow(title: "ProjB")
        let (windowA2, controllerA2) = try makeLiveTabWindow(title: "ProjA")
        defer {
            controllerA2.close()
            controllerB1.close()
            controllerA1.close()
        }

        _ = windowA1.addTabbedWindowSafely(windowB1, ordered: .above)
        _ = windowB1.addTabbedWindowSafely(windowA2, ordered: .above)

        // Even before controllerB1.tabsModel has subscribed or rebuilt its own
        // local `tabs` array, visualOrderedWindows() must read from the shared
        // store and return the grouped visual order [A1, A2, B1].
        let orderedFromB1 = try #require(controllerB1.tabsModel?.visualOrderedWindows())
        #expect(orderedFromB1.map(ObjectIdentifier.init) == [
            ObjectIdentifier(windowA1),
            ObjectIdentifier(windowA2),
            ObjectIdentifier(windowB1),
        ])

        // Verify prepareSelection preserves a scheduled rebuild so recent pwd
        // changes are not dropped, and visualOrderedWindows() flushes it cleanly.
        let orderedFromA1 = try #require(controllerA1.tabsModel?.visualOrderedWindows())
        #expect(orderedFromA1.map(ObjectIdentifier.init) == [
            ObjectIdentifier(windowA1),
            ObjectIdentifier(windowA2),
            ObjectIdentifier(windowB1),
        ])
        let store = try #require(controllerA1.tabsModel?.sharedStore)
        store.scheduleRebuild()
        #expect(store.hasPendingRebuild)
        store.prepareSelection(targetWindow: windowA2)
        #expect(store.hasPendingRebuild)
        _ = controllerA2.tabsModel?.visualOrderedWindows()
        #expect(!store.hasPendingRebuild)
    }

    @Test func nonSurfaceTabNavigationMatchesCmdShiftBrackets() throws {
        let prevEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "{",
            charactersIgnoringModifiers: "{",
            isARepeat: false,
            keyCode: 33
        ))
        let nextEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "}",
            charactersIgnoringModifiers: "}",
            isARepeat: false,
            keyCode: 30
        ))
        let plainBracket = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "[",
            charactersIgnoringModifiers: "[",
            isARepeat: false,
            keyCode: 33
        ))

        #expect(TerminalWindow.nonSurfaceTabNavigationAction(for: prevEvent) == GHOSTTY_GOTO_TAB_PREVIOUS)
        #expect(TerminalWindow.nonSurfaceTabNavigationAction(for: nextEvent) == GHOSTTY_GOTO_TAB_NEXT)
        #expect(TerminalWindow.nonSurfaceTabNavigationAction(for: plainBracket) == nil)
    }

    @Test func nonSurfaceTabNavigationMatchesChineseAndNonLatinIMEBrackets() throws {
        func makeKeyEvent(
            chars: String,
            modifiers: NSEvent.ModifierFlags = [.command, .shift],
            keyCode: UInt16
        ) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        // Chinese Pinyin / CJK punctuation variants for Cmd+Shift+[ and Cmd+Shift+].
        for prevChar in ["「", "【", "『", ""] {
            let event = try makeKeyEvent(chars: prevChar, keyCode: 33)
            #expect(TerminalWindow.nonSurfaceTabNavigationAction(for: event) == GHOSTTY_GOTO_TAB_PREVIOUS)
        }
        for nextChar in ["」", "】", "』", ""] {
            let event = try makeKeyEvent(chars: nextChar, keyCode: 30)
            #expect(TerminalWindow.nonSurfaceTabNavigationAction(for: event) == GHOSTTY_GOTO_TAB_NEXT)
        }

        // Non-ASCII character from another non-Latin layout still resolves via ASCII-capable layout / ANSI keyCode.
        let cyrillicPrev = try makeKeyEvent(chars: "Х", keyCode: 33)
        let cyrillicNext = try makeKeyEvent(chars: "Ъ", keyCode: 30)
        #expect(TerminalWindow.nonSurfaceTabNavigationAction(for: cyrillicPrev) == GHOSTTY_GOTO_TAB_PREVIOUS)
        #expect(TerminalWindow.nonSurfaceTabNavigationAction(for: cyrillicNext) == GHOSTTY_GOTO_TAB_NEXT)

        // Concrete non-bracket ASCII characters (e.g. German QWERTZ '+' on keyCode 30 or 'A') must not match.
        let nonBracketPlus = try makeKeyEvent(chars: "+", keyCode: 30)
        let nonBracketA = try makeKeyEvent(chars: "A", keyCode: 0)
        let chineseWithoutShift = try makeKeyEvent(chars: "【", modifiers: [.command], keyCode: 33)
        #expect(TerminalWindow.nonSurfaceTabNavigationAction(for: nonBracketPlus) == nil)
        #expect(TerminalWindow.nonSurfaceTabNavigationAction(for: nonBracketA) == nil)
        #expect(TerminalWindow.nonSurfaceTabNavigationAction(for: chineseWithoutShift) == nil)
    }

    @Test func collapsedRightSidebarEmitsZeroSwiftUIInvalidationsAcrossTabSwitches() throws {
        let (windowA, controllerA) = try makeLiveTabWindow(title: "CollapsedA")
        let (windowB, controllerB) = try makeLiveTabWindow(title: "CollapsedB")
        defer {
            controllerB.close()
            controllerA.close()
        }

        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)

        let wasExpanded = RightSidebarVisibility.shared.isExpanded
        if wasExpanded { RightSidebarVisibility.shared.toggle() }
        defer {
            if wasExpanded && !RightSidebarVisibility.shared.isExpanded {
                RightSidebarVisibility.shared.expand()
            }
        }

        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerA, in: windowA)
        let coord = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: windowA))
        #expect(!coord.rightSidebarState.isExpanded)

        var invalidations = 0
        let cancellable = coord.rightSidebarState.objectWillChange.sink {
            invalidations += 1
        }
        defer { cancellable.cancel() }

        // Repeatedly switching between Tab A and Tab B while the right sidebar
        // is collapsed must trigger zero SwiftUI right-sidebar invalidations.
        for _ in 0..<5 {
            TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerB, in: windowB)
            TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerA, in: windowA)
        }
        #expect(invalidations == 0)

        // Redundant activate on the already-active window must be a pure no-op.
        let reparentsBefore = coord.reparentCount
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controllerA, in: windowA)
        #expect(coord.reparentCount == reparentsBefore)
    }

    @Test func visualAgentCreationTabUsesGenericNewAgentSessionTitle() throws {
        let (window, controller) = try makeLiveTabWindow(title: "zsh")
        defer {
            controller.close()
        }

        let draftAgy = VisualAgentCreationDraft(
            workingDirectory: "/tmp/visual-creation-test",
            selectedAgentID: ALAgentCatalog.agy.id
        )
        controller.presentVisualAgentCreation(draftAgy)

        let model = try #require(controller.tabsModel)
        model.rebuild(assumingSelected: window)

        let expectedTitle = String(localized: "New Agent Session")
        let tabAgy = try #require(model.tabs.first(where: { $0.window === window }))
        #expect(tabAgy.title == expectedTitle)
        #expect(tabAgy.surfaceTitles.first?.title == expectedTitle)
        #expect(tabAgy.pwd == draftAgy.normalizedWorkingDirectory)
        #expect(tabAgy.agentSessionTitle == nil)

        let snapshot = TabDetailMetadataBuilder.snapshot(for: window, usage: nil)
        #expect(snapshot.fullTitle == expectedTitle)
        #expect(snapshot.directory == draftAgy.normalizedWorkingDirectory)

        // Changing the draft's selected Agent must keep the same generic sidebar title.
        let draftClaude = VisualAgentCreationDraft(
            workingDirectory: "/tmp/visual-creation-test",
            selectedAgentID: ALAgentCatalog.claude.id
        )
        controller.presentVisualAgentCreation(draftClaude)
        model.rebuild(assumingSelected: window)

        let tabClaude = try #require(model.tabs.first(where: { $0.window === window }))
        #expect(tabClaude.title == expectedTitle)
        #expect(tabClaude.surfaceTitles.first?.title == expectedTitle)
    }

    @Test func selectTabSkipsCollapsedGroupsAndCommandDigitsIgnoreCollapsedTabs() throws {
        let savedAutoGroup = UserDefaults.standard.object(forKey: verticalTabRailAutoGroupKey)
        let savedCollapsed = TabGroupCollapseStore.shared.collapsedGroupIDs
        let savedSidebarExpanded = LeftSidebarVisibility.shared.isExpanded
        UserDefaults.standard.set(true, forKey: verticalTabRailAutoGroupKey)
        if !LeftSidebarVisibility.shared.isExpanded {
            LeftSidebarVisibility.shared.expand()
        }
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
            if LeftSidebarVisibility.shared.isExpanded != savedSidebarExpanded {
                LeftSidebarVisibility.shared.toggle()
            }
        }

        // Three groups: GroupA [A1], GroupB [B1, B2, B3], GroupC [C1, C2].
        let (windowA1, controllerA1) = try makeLiveTabWindow(title: "GroupA")
        let (windowB1, controllerB1) = try makeLiveTabWindow(title: "GroupB")
        let (windowB2, controllerB2) = try makeLiveTabWindow(title: "GroupB")
        let (windowB3, controllerB3) = try makeLiveTabWindow(title: "GroupB")
        let (windowC1, controllerC1) = try makeLiveTabWindow(title: "GroupC")
        let (windowC2, controllerC2) = try makeLiveTabWindow(title: "GroupC")
        let controllers = [controllerA1, controllerB1, controllerB2, controllerB3, controllerC1, controllerC2]
        defer {
            for controller in controllers.reversed() {
                controller.close()
            }
        }

        guard controllerA1.usesVerticalTabs else { return }

        _ = windowA1.addTabbedWindowSafely(windowB1, ordered: .above)
        _ = windowB1.addTabbedWindowSafely(windowB2, ordered: .above)
        _ = windowB2.addTabbedWindowSafely(windowB3, ordered: .above)
        _ = windowB3.addTabbedWindowSafely(windowC1, ordered: .above)
        _ = windowC1.addTabbedWindowSafely(windowC2, ordered: .above)

        let groupAID = VerticalTabRail.groupID(host: nil, path: "/tmp/GroupA")
        let groupBID = VerticalTabRail.groupID(host: nil, path: "/tmp/GroupB")
        let groupCID = VerticalTabRail.groupID(host: nil, path: "/tmp/GroupC")

        TabGroupCollapseStore.shared.setCollapsed(true, for: groupBID)

        let orders = try #require(controllerA1.tabsModel?.navigationWindowOrders())
        #expect(orders.visual.map(ObjectIdentifier.init) == [
            ObjectIdentifier(windowA1),
            ObjectIdentifier(windowB1),
            ObjectIdentifier(windowB2),
            ObjectIdentifier(windowB3),
            ObjectIdentifier(windowC1),
            ObjectIdentifier(windowC2),
        ])
        #expect(orders.navigable.map(ObjectIdentifier.init) == [
            ObjectIdentifier(windowA1),
            ObjectIdentifier(windowC1),
            ObjectIdentifier(windowC2),
        ])

        // Compact rail displays all tiles without collapsible headers, so all
        // tabs remain navigable while the left rail is collapsed to compact mode.
        let compactOrders = try #require(controllerA1.tabsModel?.navigationWindowOrders(sidebarExpanded: false))
        #expect(compactOrders.navigable.count == 6)

        let tabGroup = try #require(windowA1.tabGroup)
        tabGroup.selectedWindow = windowA1

        // Next tab from A1 skips collapsed GroupB and lands on C1.
        #expect(controllerA1.selectTab(tab: GHOSTTY_GOTO_TAB_NEXT, requireKeyWindow: false))
        #expect(tabGroup.selectedWindow === windowC1)

        // Previous tab from C1 skips collapsed GroupB and returns to A1.
        #expect(controllerC1.selectTab(tab: GHOSTTY_GOTO_TAB_PREVIOUS, requireKeyWindow: false))
        #expect(tabGroup.selectedWindow === windowA1)

        // Cmd+2 ignores collapsed GroupB and jumps directly to C1; Cmd+3 goes to C2.
        #expect(controllerA1.selectTab(tab: ghostty_action_goto_tab_e(rawValue: 2), requireKeyWindow: false))
        #expect(tabGroup.selectedWindow === windowC1)
        #expect(controllerC1.selectTab(tab: ghostty_action_goto_tab_e(rawValue: 3), requireKeyWindow: false))
        #expect(tabGroup.selectedWindow === windowC2)
        #expect(controllerC2.selectTab(tab: ghostty_action_goto_tab_e(rawValue: 1), requireKeyWindow: false))
        #expect(tabGroup.selectedWindow === windowA1)

        // Cmd+9 (last_tab) jumps to the last visible tab C2.
        #expect(controllerA1.selectTab(tab: GHOSTTY_GOTO_TAB_LAST, requireKeyWindow: false))
        #expect(tabGroup.selectedWindow === windowC2)

        // When the currently selected tab is inside collapsed GroupB, Prev/Next
        // jump outward to A1 / C1 instead of stepping through collapsed siblings.
        tabGroup.selectedWindow = windowB2
        #expect(controllerB2.selectTab(tab: GHOSTTY_GOTO_TAB_NEXT, requireKeyWindow: false))
        #expect(tabGroup.selectedWindow === windowC1)

        tabGroup.selectedWindow = windowB2
        #expect(controllerB2.selectTab(tab: GHOSTTY_GOTO_TAB_PREVIOUS, requireKeyWindow: false))
        #expect(tabGroup.selectedWindow === windowA1)

        tabGroup.selectedWindow = windowB2
        #expect(controllerB2.selectTab(tab: ghostty_action_goto_tab_e(rawValue: 2), requireKeyWindow: false))
        #expect(tabGroup.selectedWindow === windowC1)

        // Collapse GroupC as well: only A1 remains visible. Prev/Next/Cmd+2/Cmd+9
        // from A1 must not enter collapsed groups, including via NSWindow.selectNextTab.
        TabGroupCollapseStore.shared.setCollapsed(true, for: groupCID)
        tabGroup.selectedWindow = windowA1
        #expect(!controllerA1.selectTab(tab: GHOSTTY_GOTO_TAB_NEXT, requireKeyWindow: false))
        #expect(!controllerA1.selectTab(tab: GHOSTTY_GOTO_TAB_PREVIOUS, requireKeyWindow: false))
        #expect(!controllerA1.selectTab(tab: ghostty_action_goto_tab_e(rawValue: 2), requireKeyWindow: false))
        #expect(!controllerA1.selectTab(tab: GHOSTTY_GOTO_TAB_LAST, requireKeyWindow: false))
        windowA1.selectNextTab(nil)
        #expect(tabGroup.selectedWindow === windowA1)
        windowA1.selectPreviousTab(nil)
        #expect(tabGroup.selectedWindow === windowA1)

        // Collapse GroupA too (all groups collapsed): navigation must stay put.
        TabGroupCollapseStore.shared.setCollapsed(true, for: groupAID)
        #expect(!controllerA1.selectTab(tab: GHOSTTY_GOTO_TAB_NEXT, requireKeyWindow: false))
        #expect(!controllerA1.selectTab(tab: ghostty_action_goto_tab_e(rawValue: 1), requireKeyWindow: false))
        windowA1.selectNextTab(nil)
        #expect(tabGroup.selectedWindow === windowA1)
    }

    @Test func prepareSelectionSynchronouslyRefreshesClearedAlertsOnTargetTab() throws {
        let (windowA, controllerA) = try makeLiveTabWindow(title: "TabA")
        let (windowB, controllerB) = try makeLiveTabWindow(title: "TabB")
        defer {
            controllerB.close()
            controllerA.close()
        }

        _ = windowA.addTabbedWindowSafely(windowB, ordered: .above)

        let modelA = try #require(controllerA.tabsModel)
        let modelB = try #require(controllerB.tabsModel)
        modelA.rebuild(assumingSelected: windowA)

        // When selecting Tab B after alerts are acknowledged, prepareSelection
        // refreshes the live alert flags on frame 0 without a full rebuild.
        let rebuildsBefore = TabSwitchProfiler.shared.totalFullRebuilds
        let changed = modelB.prepareForPresentation(selectedWindow: windowB)
        #expect(changed)
        #expect(TabSwitchProfiler.shared.totalFullRebuilds == rebuildsBefore)
        let selectedB = try #require(modelB.tabs.first(where: { $0.window === windowB }))
        #expect(selectedB.isSelected)
        #expect(!selectedB.hasBell)
        #expect(!selectedB.hasAgentAttention)
        #expect(!selectedB.hasUnseenAgentCompletion)
    }
}
