import Testing
import Foundation
import AppKit
import SwiftUI
import GhosttyKit
@testable import Adeck

@Suite
struct VerticalTabRailTests {
    @MainActor
    @Test
    func numericShortcutsFollowGroupedVisualOrder() {
        let tabs = [makeTab(path: "/nodeath"), makeTab(path: "/nodeath"),
                    makeTab(path: "/agentic-tty"), makeTab(path: "/nodeath")]
        let visual = WindowTabsModel.visualOrder(for: tabs, autoGroup: true)
        #expect(visual.map(\.id) == [tabs[0], tabs[1], tabs[3], tabs[2]].map(\.id))
        #expect(visual.compactMap { WindowTabsModel.shortcutIndex(for: $0, in: tabs, autoGroup: true) }
            == [1, 2, 3, 4])
        #expect(WindowTabsModel.shortcutIndex(for: tabs[3], in: tabs, autoGroup: false) == 4)
        #expect(WindowTabsModel.visualOrder(for: tabs, autoGroup: false).map(\.id) == tabs.map(\.id))
    }

    @MainActor
    @Test
    func numericShortcutsStopAfterNineVisibleTabs() {
        let tabs = (0..<10).map { makeTab(path: "/group\($0 % 2)") }
        let visual = WindowTabsModel.visualOrder(for: tabs, autoGroup: true)
        #expect(visual.compactMap { WindowTabsModel.shortcutIndex(for: $0, in: tabs, autoGroup: true) }
            == Array(1...9))
        #expect(WindowTabsModel.shortcutIndex(for: visual[9], in: tabs, autoGroup: true) == nil)
        let regrouped = Array(tabs.reversed())
        let reordered = WindowTabsModel.visualOrder(for: regrouped, autoGroup: true)
        #expect(WindowTabsModel.shortcutIndex(for: reordered[0], in: regrouped, autoGroup: true) == 1)
    }

    @MainActor
    @Test
    func collapsedGroupsAreSkippedInVisualOrderAndShortcutIndices() {
        let tabA = makeTab(path: "/agentic-tty")
        let tabB1 = makeTab(path: "/adeck1")
        let tabB2 = makeTab(path: "/adeck1")
        let tabB3 = makeTab(path: "/adeck1")
        let tabC1 = makeTab(path: "/picture_books")
        let tabC2 = makeTab(path: "/picture_books")
        let remote1 = makeTab(path: "", title: "dev@example.test:/srv/app")
        let remote2 = makeTab(path: "", title: "dev@example.test:/srv/api")
        let tabs = [tabA, tabB1, tabB2, tabB3, tabC1, tabC2, remote1, remote2]

        let collapsedLocal = VerticalTabRail.groupID(host: nil, path: "/adeck1")
        let collapsedRemote = VerticalTabRail.groupID(host: "example.test", path: "/srv/app")
        let sections = VerticalTabRail.buildHostSections(from: tabs)
        let builtGroupIDs = Set(sections.flatMap(\.groups).map(\.id))
        #expect(builtGroupIDs.contains(collapsedLocal))
        #expect(builtGroupIDs.contains(collapsedRemote))
        let collapsed: Set<String> = [collapsedLocal, collapsedRemote]

        let visible = WindowTabsModel.visualOrder(
            for: tabs,
            autoGroup: true,
            excludingCollapsedGroupIDs: collapsed
        )
        #expect(visible.map(\.id) == [tabA.id, tabC1.id, tabC2.id, remote2.id])
        #expect(WindowTabsModel.shortcutIndex(for: tabA, in: tabs, autoGroup: true, excludingCollapsedGroupIDs: collapsed) == 1)
        #expect(WindowTabsModel.shortcutIndex(for: tabB1, in: tabs, autoGroup: true, excludingCollapsedGroupIDs: collapsed) == nil)
        #expect(WindowTabsModel.shortcutIndex(for: tabB2, in: tabs, autoGroup: true, excludingCollapsedGroupIDs: collapsed) == nil)
        #expect(WindowTabsModel.shortcutIndex(for: tabC1, in: tabs, autoGroup: true, excludingCollapsedGroupIDs: collapsed) == 2)
        #expect(WindowTabsModel.shortcutIndex(for: tabC2, in: tabs, autoGroup: true, excludingCollapsedGroupIDs: collapsed) == 3)
        #expect(WindowTabsModel.shortcutIndex(for: remote1, in: tabs, autoGroup: true, excludingCollapsedGroupIDs: collapsed) == nil)
        #expect(WindowTabsModel.shortcutIndex(for: remote2, in: tabs, autoGroup: true, excludingCollapsedGroupIDs: collapsed) == 4)

        // When auto-grouping is disabled, collapsed group IDs do not hide flat rows.
        let ungrouped = WindowTabsModel.visualOrder(
            for: tabs,
            autoGroup: false,
            excludingCollapsedGroupIDs: collapsed
        )
        #expect(ungrouped.map(\.id) == tabs.map(\.id))
    }

    @Test
    func tabNavigationSkipsCollapsedTabsAndResolvesFromCollapsedSelection() {
        let visual = ["A1", "B1", "B2", "B3", "C1", "C2"]
        let navigable = ["A1", "C1", "C2"]

        // Previous/Next skip the collapsed middle group B1..B3.
        #expect(TerminalTabNavigation.destination(
            requested: GHOSTTY_GOTO_TAB_NEXT.rawValue,
            selected: "A1",
            visualOrder: visual,
            navigableOrder: navigable,
            isSame: ==
        ) == "C1")
        #expect(TerminalTabNavigation.destination(
            requested: GHOSTTY_GOTO_TAB_PREVIOUS.rawValue,
            selected: "C1",
            visualOrder: visual,
            navigableOrder: navigable,
            isSame: ==
        ) == "A1")
        #expect(TerminalTabNavigation.destination(
            requested: GHOSTTY_GOTO_TAB_PREVIOUS.rawValue,
            selected: "A1",
            visualOrder: visual,
            navigableOrder: navigable,
            isSame: ==
        ) == "C2")

        // Numeric shortcuts and last_tab ignore collapsed tabs.
        #expect(TerminalTabNavigation.destination(
            requested: 1,
            selected: "C1",
            visualOrder: visual,
            navigableOrder: navigable,
            isSame: ==
        ) == "A1")
        #expect(TerminalTabNavigation.destination(
            requested: 2,
            selected: "A1",
            visualOrder: visual,
            navigableOrder: navigable,
            isSame: ==
        ) == "C1")
        #expect(TerminalTabNavigation.destination(
            requested: 3,
            selected: "A1",
            visualOrder: visual,
            navigableOrder: navigable,
            isSame: ==
        ) == "C2")
        #expect(TerminalTabNavigation.destination(
            requested: 8,
            selected: "A1",
            visualOrder: visual,
            navigableOrder: navigable,
            isSame: ==
        ) == "C2")
        #expect(TerminalTabNavigation.destination(
            requested: GHOSTTY_GOTO_TAB_LAST.rawValue,
            selected: "A1",
            visualOrder: visual,
            navigableOrder: navigable,
            isSame: ==
        ) == "C2")

        // When the currently selected tab itself is inside the collapsed group,
        // Prev/Next step outward to the nearest visible tab in each direction.
        #expect(TerminalTabNavigation.destination(
            requested: GHOSTTY_GOTO_TAB_PREVIOUS.rawValue,
            selected: "B2",
            visualOrder: visual,
            navigableOrder: navigable,
            isSame: ==
        ) == "A1")
        #expect(TerminalTabNavigation.destination(
            requested: GHOSTTY_GOTO_TAB_NEXT.rawValue,
            selected: "B2",
            visualOrder: visual,
            navigableOrder: navigable,
            isSame: ==
        ) == "C1")
        #expect(TerminalTabNavigation.destination(
            requested: 2,
            selected: "B2",
            visualOrder: visual,
            navigableOrder: navigable,
            isSame: ==
        ) == "C1")

        // When only one tab is visible, cycling from it is a no-op, whereas
        // cycling from a collapsed tab still jumps out to the lone visible tab.
        #expect(!TerminalTabNavigation.canCycleTabs(selected: "A1", navigableOrder: ["A1"], isSame: ==))
        #expect(TerminalTabNavigation.canCycleTabs(selected: "B1", navigableOrder: ["A1"], isSame: ==))
        #expect(TerminalTabNavigation.destination(
            requested: GHOSTTY_GOTO_TAB_NEXT.rawValue,
            selected: "A1",
            visualOrder: visual,
            navigableOrder: ["A1"],
            isSame: ==
        ) == nil)
        #expect(TerminalTabNavigation.destination(
            requested: GHOSTTY_GOTO_TAB_NEXT.rawValue,
            selected: "B1",
            visualOrder: visual,
            navigableOrder: ["A1"],
            isSame: ==
        ) == "A1")

        // When all groups are collapsed, every navigation request returns nil.
        #expect(!TerminalTabNavigation.canCycleTabs(selected: "A1", navigableOrder: [], isSame: ==))
        for request in [GHOSTTY_GOTO_TAB_PREVIOUS.rawValue, GHOSTTY_GOTO_TAB_NEXT.rawValue, GHOSTTY_GOTO_TAB_LAST.rawValue, 1, 2] {
            #expect(TerminalTabNavigation.destination(
                requested: request,
                selected: "A1",
                visualOrder: visual,
                navigableOrder: [],
                isSame: ==
            ) == nil)
        }
    }

    @MainActor
    private func makeTab(path: String, title: String = "Terminal") -> WindowTabsModel.Tab {
        let window = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return WindowTabsModel.Tab(
            id: ObjectIdentifier(window), title: title, surfaceTitles: [], isSelected: false,
            hasBell: false, hasAgentAttention: false, tabColor: .none, window: window, pwd: path)
    }

    @Test
    func closingWindowIsExcludedAfterItsContentViewIsCleared() {
        #expect(WindowTabsModel.shouldIncludeTab(
            hasContentView: true,
            hasPersistableSession: true))
        #expect(!WindowTabsModel.shouldIncludeTab(
            hasContentView: false,
            hasPersistableSession: true))
    }

    @Test
    func deferredSessionIsIncludedWithoutLiveSurface() {
        #expect(WindowTabsModel.shouldIncludeTab(
            hasContentView: true,
            hasPersistableSession: true))
        #expect(!WindowTabsModel.shouldIncludeTab(
            hasContentView: true,
            hasPersistableSession: false))
    }

    @Test
    func marqueeOnlyTravelsWhenTitleOverflows() {
        #expect(TabTitleMarqueeMetrics.travelDistance(textWidth: 100, viewportWidth: 100) == 0)
        #expect(TabTitleMarqueeMetrics.travelDistance(textWidth: 101, viewportWidth: 100) == 0)
        #expect(TabTitleMarqueeMetrics.travelDistance(textWidth: 101.1, viewportWidth: 100) == 2)
        #expect(TabTitleMarqueeMetrics.travelDistance(textWidth: 160, viewportWidth: 100) == 60)
    }

    @Test
    func nativeAgentStatusPrefixCanBeNormalized() {
        #expect("🔔 ✳ Claude Code".strippingNotificationBellPrefix == "✳ Claude Code")
        #expect("🔔 ✳ Claude Code".strippingBellPrefix == "Claude Code")
    }

    @MainActor
    @Test(arguments: ["✳ Claude Code", "⏺ Claude Code", "Claude Code"])
    func nativeAgentStatusIsPreservedInDisplayedTitle(title: String) {
        #expect(VerticalTabRail.displayTitle(title) == title)
        #expect(VerticalTabRail.displayTitle("🔔 🔔 " + title) == title)
    }

    @MainActor
    @Test
    func displayedTitleStillMovesRemoteHostToSectionDivider() {
        #expect(VerticalTabRail.displayTitle("🔔 dev@example.test:/workspace") == "/workspace")
    }

    @MainActor
    @Test
    func titlebarUsesTheRailNameAndPreservesRemoteContext() {
        #expect(VerticalTabRail.titlebarTitle(
            workingDirectory: "/Users/test/Projects/Works/sample-workspace", title: "🔔 *fix-nle-source-ssue")
            == ".../Projects/Works/sample-workspace -> *fix-nle-source-ssue")
        #expect(VerticalTabRail.titlebarTitle(
            workingDirectory: "/tmp/local", title: "🔔 dev@example.test:/workspace")
            == "dev@example.test:/workspace")
        #expect(VerticalTabRail.titlebarTitle(
            workingDirectory: "/Users/test/Projects/Personal/agentic-tty",
            title: "🔔 ✳ Claude Code",
            userPrompt: "Show prompt in top tab title")
            == ".../Projects/Personal/agentic-tty -> ✳ Show prompt in top tab title")
        #expect(VerticalTabRail.titlebarTitle(
            workingDirectory: "/tmp/local",
            title: "🔔 dev@example.test:/workspace",
            userPrompt: "Inspect server logs")
            == "dev@example.test:/workspace -> Inspect server logs")
    }

    @Test
    func collapsedSidebarsKeepVisibleRails() {
        #expect(VerticalTabRailLayout.width(isExpanded: false, preferredWidth: 260) == 52)
        #expect(VerticalTabRailLayout.width(isExpanded: true, preferredWidth: 260) == 260)
        #expect(VerticalTabRailLayout.width(isExpanded: true, preferredWidth: 40) == 120)
        #expect(VerticalTabRailLayout.width(isExpanded: true, preferredWidth: 900) == 400)
        #expect(ALLauncherTerminalTabRailLayout.compactWidth == CGFloat(VerticalTabRailLayout.compactWidth))
        #expect(ALLauncherTerminalTabRailLayout.width(isCollapsed: true) == 52)
        #expect(ALLauncherTerminalTabRailLayout.width(isCollapsed: false) == 152)
        #expect(RightSidebarLayout.compactWidth == 48)
        #expect(RightSidebarLayout.contentWidth(isExpanded: false, preferredWidth: 280) == 48)
        #expect(RightSidebarLayout.contentWidth(isExpanded: true, preferredWidth: 280) == 280)
        #expect(RightSidebarLayout.contentWidth(isExpanded: true, preferredWidth: 20) == 200)
        #expect(RightSidebarLayout.contentWidth(isExpanded: true, preferredWidth: 900) == 640)
    }

    @Test
    func compactTabStatusColorFollowsCanonicalPriority() {
        #expect(TabRailCompactMetrics.statusColor(
            hasAgentAttention: true,
            agentExecutionStatus: .waiting,
            hasBell: true
        ) == TabRailAdaptiveColor.attentionRedColor)
        #expect(TabRailCompactMetrics.statusColor(
            hasAgentAttention: false,
            agentExecutionStatus: .waiting,
            hasBell: true
        ) == TabRailAdaptiveColor.waitingOrangeColor)
        #expect(TabRailCompactMetrics.statusColor(
            hasAgentAttention: false,
            agentExecutionStatus: .working,
            hasBell: true
        ) == TabRailAdaptiveColor.bellColor)
        #expect(TabRailCompactMetrics.statusColor(
            hasAgentAttention: false,
            agentExecutionStatus: nil,
            hasBell: false,
            hasUnseenAgentCompletion: true
        ) == TabRailAdaptiveColor.runningGreenColor)
        #expect(TabRailCompactMetrics.statusColor(
            hasAgentAttention: false,
            agentExecutionStatus: nil,
            hasBell: true,
            hasUnseenAgentCompletion: true
        ) == TabRailAdaptiveColor.runningGreenColor)
        #expect(TabRailCompactMetrics.statusColor(
            hasAgentAttention: false,
            agentExecutionStatus: .waiting,
            hasBell: false,
            hasUnseenAgentCompletion: true
        ) == TabRailAdaptiveColor.waitingOrangeColor)
        #expect(TabRailCompactMetrics.statusColor(
            hasAgentAttention: true,
            agentExecutionStatus: nil,
            hasBell: false,
            hasUnseenAgentCompletion: true
        ) == TabRailAdaptiveColor.attentionRedColor)
        #expect(TabRailCompactMetrics.statusColor(
            hasAgentAttention: false,
            agentExecutionStatus: .working,
            hasBell: false
        ) == TabRailAdaptiveColor.runningGreenColor)
        #expect(TabRailCompactMetrics.statusColor(
            hasAgentAttention: false,
            agentExecutionStatus: nil,
            hasBell: false
        ) == nil)
    }

    @Test
    func leftSidebarDragWidthTracksPointerAndClampsToContainerBounds() {
        #expect(VerticalTabRailLayout.dragWidth(pointerX: 244, containerWidth: 1000) == 240)
        #expect(VerticalTabRailLayout.dragWidth(pointerX: 20, containerWidth: 1000) == 120)
        #expect(VerticalTabRailLayout.dragWidth(pointerX: 900, containerWidth: 1000) == 400)
        #expect(VerticalTabRailLayout.dragWidth(pointerX: 350, containerWidth: 360) == 240)
        #expect(VerticalTabRailLayout.dragWidth(pointerX: 350, containerWidth: 180) == 120)
    }

    @MainActor
    @Test(arguments: [false, true])
    func sidebarTitlebarControlsPreserveConfiguredWindowChrome(fullSizeContent: Bool) {
        var styleMask: NSWindow.StyleMask = [.titled, .closable]
        if fullSizeContent { styleMask.insert(.fullSizeContentView) }
        let window = TerminalWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: styleMask,
            backing: .buffered,
            defer: true)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = fullSizeContent
        defer { window.close() }

        window.enableVerticalSidebarTitlebarControls()
        window.enableVerticalSidebarTitlebarControls()
        #expect(window.styleMask == styleMask)
        #expect(window.titlebarAppearsTransparent == fullSizeContent)

        window.disableVerticalSidebarTitlebarControls()
        #expect(window.styleMask == styleMask)
        #expect(window.titlebarAppearsTransparent == fullSizeContent)
    }

    @Test
    func sidebarOrderNormalizesSavedIdentifiers() {
        #expect(SidebarModule.allCases == [.agent, .fileTree, .changes, .history])
        #expect(SidebarModule.normalizedOrder([]) == [.agent, .fileTree, .changes, .history])
        #expect(SidebarModule.normalizedOrder(["unknown", "history", "history", "fileTree"])
            == [.history, .fileTree, .agent, .changes])
    }

    @MainActor
    @Test
    func sidebarOrderPersistsAcrossStoreInstances() throws {
        let suite = "SidebarOrderTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RightSidebarOrder(defaults: defaults)
        #expect(store.modules == [.agent, .fileTree, .changes, .history])
        #expect(store.modules(for: .terminal) == [.agent, .fileTree, .changes, .history])
        #expect(store.modules(for: .bot) == [.fileTree, .changes])
        #expect(store.fallbackModule(for: .bot) == .fileTree)

        let reordered: [SidebarModule] = [.fileTree, .agent, .history, .changes]
        store.update(reordered)
        #expect(RightSidebarOrder(defaults: defaults).modules == reordered)
        #expect(defaults.stringArray(forKey: RightSidebarOrder.defaultsKey) == reordered.map(\.rawValue))
    }

    @MainActor
    @Test
    func sidebarBotAndTerminalReorderSyncGloballyPreservingHiddenSlots() throws {
        let suite = "SidebarOrderSyncTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RightSidebarOrder(defaults: defaults)

        // Default order puts File Tree 2nd in Terminal and 1st in Bot.
        #expect(store.modules(for: .terminal) == [.agent, .fileTree, .changes, .history])
        #expect(store.modules(for: .bot) == [.fileTree, .changes])

        // Reordering inside Bot swaps File Tree & Changes globally while keeping
        // Agent at index 0 and History at index 3.
        store.updateVisible([.changes, .fileTree], for: .bot)
        #expect(store.modules == [.agent, .changes, .fileTree, .history])
        #expect(store.modules(for: .terminal) == [.agent, .changes, .fileTree, .history])
        #expect(store.modules(for: .bot) == [.changes, .fileTree])
        #expect(store.fallbackModule(for: .bot) == .changes)

        // Reordering in Terminal propagates immediately to Bot's subset order.
        store.updateVisible([.fileTree, .agent, .history, .changes], for: .terminal)
        #expect(store.modules == [.fileTree, .agent, .history, .changes])
        #expect(store.modules(for: .bot) == [.fileTree, .changes])

        // Reordering in Bot when hidden tabs sit between File Tree and Changes
        // preserves those hidden slots in place.
        store.updateVisible([.changes, .fileTree], for: .bot)
        #expect(store.modules == [.changes, .agent, .history, .fileTree])
        #expect(RightSidebarOrder(defaults: defaults).modules == [.changes, .agent, .history, .fileTree])

        // Bot effective module resolution always clamps to supported modules.
        #expect(
            SharedRightSidebarState.resolveEffectiveModule(
                mode: .bot,
                terminalModule: .agent,
                botModule: nil,
                order: store
            ) == .changes
        )
        #expect(
            SharedRightSidebarState.resolveEffectiveModule(
                mode: .bot,
                terminalModule: .fileTree,
                botModule: nil,
                order: store
            ) == .fileTree
        )
        #expect(
            SharedRightSidebarState.resolveEffectiveModule(
                mode: .bot,
                terminalModule: .agent,
                botModule: .fileTree,
                order: store
            ) == .fileTree
        )
        #expect(
            SharedRightSidebarState.resolveEffectiveModule(
                mode: .terminal,
                terminalModule: .agent,
                botModule: .fileTree,
                order: store
            ) == .agent
        )
    }

    @Test
    func sidebarReorderUsesVariableWidthMidpoints() {
        let order: [SidebarModule] = [.agent, .fileTree, .changes, .history]
        let frames: [SidebarModule: CGRect] = [
            .agent: CGRect(x: 10, y: 8, width: 28, height: 22),
            .fileTree: CGRect(x: 42, y: 8, width: 28, height: 22),
            .changes: CGRect(x: 74, y: 8, width: 90, height: 22),
            .history: CGRect(x: 168, y: 8, width: 28, height: 22),
        ]
        #expect(SidebarModule.reordered(order, dragging: .agent, translation: 0, frames: frames) == order)
        #expect(SidebarModule.reordered(order, dragging: .agent, translation: 94, frames: frames)
            == [.fileTree, .agent, .changes, .history])
        #expect(SidebarModule.reordered(order, dragging: .agent, translation: 96, frames: frames)
            == [.fileTree, .changes, .agent, .history])
        #expect(SidebarModule.reordered(order, dragging: .changes, translation: -110, frames: frames)
            == [.changes, .agent, .fileTree, .history])
        #expect(SidebarModule.reordered(order, dragging: .agent, translation: 500, frames: frames)
            == [.fileTree, .changes, .history, .agent])
        #expect(SidebarModule.reordered(order, dragging: .changes, translation: -500, frames: [:]) == order)

        // Vertical axis reorder for the collapsed compact icon strip.
        let verticalFrames: [SidebarModule: CGRect] = [
            .fileTree: CGRect(x: 8, y: 8, width: 32, height: 32),
            .changes: CGRect(x: 8, y: 46, width: 32, height: 32),
        ]
        #expect(
            SidebarModule.reordered(
                [.fileTree, .changes],
                dragging: .fileTree,
                translation: 45,
                frames: verticalFrames,
                axis: .vertical
            ) == [.changes, .fileTree]
        )
    }

    @MainActor
    @Test
    func sidebarDragPreviewDoesNotPersistUntilCommitted() throws {
        let suite = "SidebarOrderTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RightSidebarOrder(defaults: defaults)
        let preview = SidebarModule.reordered(
            store.modules,
            dragging: .history,
            translation: -500,
            frames: [.history: CGRect(x: 150, y: 0, width: 28, height: 22)])
        #expect(preview != store.modules)
        #expect(RightSidebarOrder(defaults: defaults).modules == SidebarModule.allCases)
        #expect(defaults.object(forKey: RightSidebarOrder.defaultsKey) == nil)
    }

    @Test
    func hoverMarqueeIsSlowerThanAutomaticMarquee() {
        let automatic = TabTitleMarqueeMetrics.duration(distance: 160, pace: .automatic)
        let hover = TabTitleMarqueeMetrics.duration(distance: 160, pace: .hover)

        #expect(hover > automatic)
        #expect(TabTitleMarqueeMetrics.duration(distance: 1, pace: .automatic) == 1.8)
        #expect(TabTitleMarqueeMetrics.duration(distance: 1, pace: .hover) == 2.4)
    }

    @MainActor
    @Test
    func cursorTrailingStatusIndicatorsUseCompactCodexLikeGlyphs() {
        let cases: [(raw: String, expected: String)] = [
            ("New Message Summary - ⏳ Working ···", "◐ New Message Summary"),
            ("New Message Summary - ⏳ Working .··", "◓ New Message Summary"),
            ("New Message Summary - ⏳ Working ..·", "◑ New Message Summary"),
            ("New Message Summary - ⏳ Working ...", "◒ New Message Summary"),
            ("New Message Summary - ⏳ Working", "◐ New Message Summary"),
            ("New Message Summary - ⌨️ Running shell command", "◐ New Message Summary"),
            ("New Message Summary - 🧭 Planning", "◐ New Message Summary"),
            ("New Message Summary - 🔐 Waiting for confirmation", "● New Message Summary"),
            ("New Message Summary - ❓ Waiting for you", "● New Message Summary"),
            ("New Message Summary - 📝 Reviewing changes", "◐ New Message Summary"),
            ("New Message Summary - 📋 Queued", "◌ New Message Summary"),
            ("New Message Summary - 🔄 Reconnecting", "◐ New Message Summary"),
            ("New Message Summary - 📂 Loading conversation", "◐ New Message Summary"),
            ("New Message Summary - 📤 Moving to cloud", "◐ New Message Summary"),
            ("New Message Summary - ✅ Ready", "New Message Summary"),
            ("🔔 Fix API - v2 - 🔐 Waiting for confirmation", "● Fix API - v2"),
            ("Cursor Agent (local-agent) - ✅ Ready", "Cursor Agent (local-agent)"),
            ("New Message Summary - ⏳ Working ..· (feat-auth)", "◑ New Message Summary (feat-auth)"),
            ("dev@example.test:New Message Summary - ⏳ Working ...", "◒ New Message Summary"),
        ]
        for item in cases {
            #expect(VerticalTabRail.displayTitle(item.raw) == item.expected)
        }
    }

    @MainActor
    @Test
    func nonCursorHyphenatedTitlesRemainUnchanged() {
        for title in ["my-app - README.md", "Cursor Agent", "◐ seamless-up", " - ✅ Ready"] {
            #expect(VerticalTabRail.displayTitle(title) == title)
        }
    }

    @MainActor
    @Test
    func cursorTrailingStatusIsStrippedFromNormalizedAndStoredTitles() {
        let working = "🔔 New Message Summary - ⏳ Working ..·"
        #expect(working.strippingBellPrefix == "New Message Summary")
        #expect(working.leadingStatusGlyphPrefix == "◑ ")
        #expect(AgentSessionTitleStore.usableTitle(working) == "New Message Summary")

        let shellRunning = "New Message Summary - ⌨️ Running shell command (feat-wt)"
        #expect(shellRunning.strippingBellPrefix == "New Message Summary (feat-wt)")
        #expect(shellRunning.leadingStatusGlyphPrefix == "◐ ")
        #expect(AgentSessionTitleStore.usableTitle(shellRunning) == "New Message Summary (feat-wt)")
    }

    @MainActor
    @Test
    func rawAgentLaunchCommandsAreRejectedAsSessionTitles() {
        for rawCommand in [
            "agy",
            "agy --dangerously-skip-permissions",
            "agy --resume c15cfa79",
            "🔔 agy --dangerously-skip-permissions",
            "claude --resume 1234",
            "codex resume 5678",
            "cursor-agent --model sonnet",
            "Claude Code",
            "zsh",
            "cd -- /Users/dev/Projects/adeck",
            " cd -- /Users/dev/Projects/adeck && agy --dangerously-skip-permissions --model gemini-4-neon-high",
            "cd ~/Projects/adeck1 && claude --permission-mode acceptEdits",
            "FOO=1 env claude --model sonnet",
            "exec codex --full-auto",
            "'/Applications/My Tools/claude' --model opus",
            "cd -- '/Users/me/My Project' && agy --model gemini-4-neon-high",
            "…/Projects/Personal/agentic-tty",
        ] {
            #expect(AgentSessionTitleStore.usableTitle(rawCommand) == nil)
        }
        #expect(AgentSessionTitleStore.usableTitle("Fix agy title fallback") == "Fix agy title fallback")
        #expect(AgentSessionTitleStore.usableTitle("agy 标题排查") == "agy 标题排查")
        #expect(AgentSessionTitleStore.usableTitle("Fix cd command bug") == "Fix cd command bug")
        #expect(AgentSessionTitleStore.usableTitle("Investigate cd && agy startup") == "Investigate cd && agy startup")
    }

    @MainActor
    @Test
    func residencyStateDifferentiatesLiveRestoredAndHibernatedTabs() {
        var live = makeTab(path: "/workspace")
        #expect(live.residencyState == .live)
        #expect(!live.isReclaimed)
        #expect(live.titleOpacity == 1)
        #expect(live.residencyState.leadingSymbolName == nil)
        #expect(live.residencyState.compactSymbolName == "terminal")
        #expect(live.residencyState.badgeTitle == nil)
        #expect(live.residencyState.accessibilityStatusLabel == nil)

        live.hasDeferredSurfaces = true
        #expect(live.residencyState == .restoredDeferred)
        #expect(live.isReclaimed)
        #expect(live.titleOpacity == 0.8)
        #expect(live.residencyState.leadingSymbolName == "clock.arrow.circlepath")
        #expect(live.residencyState.compactSymbolName == "clock.arrow.circlepath")
        #expect(live.residencyState.badgeTitle == nil)
        #expect(live.residencyState.accessibilityStatusLabel != nil)

        live.isHibernated = true
        #expect(live.residencyState == .hibernated)
        #expect(live.isReclaimed)
        #expect(live.titleOpacity == 0.8)
        #expect(live.residencyState.leadingSymbolName == "moon.zzz.fill")
        #expect(live.residencyState.compactSymbolName == "moon.zzz.fill")
        #expect(live.residencyState.badgeTitle != nil)
        #expect(live.residencyState.accessibilityStatusLabel != nil)
    }

    @Test
    func agentSessionTitleReplacesCommandTitleWhilePreservingStatusGlyphs() {
        #expect(VerticalTabRail.displayTitle("agy --resume c15cfa79", agentSessionTitle: "性能优化") == "性能优化")
        #expect(VerticalTabRail.displayTitle("🔔 agy --resume c15cfa79", agentSessionTitle: "性能优化") == "性能优化")
        #expect(VerticalTabRail.displayTitle("✳ claude", agentSessionTitle: "Fix login") == "✳ Fix login")
        #expect(
            VerticalTabRail.displayTitle("New Message Summary - ⏳ Working ..·", agentSessionTitle: "My Task")
                == "◑ My Task"
        )
        #expect(
            VerticalTabRail.displayTitle("agy --resume c15cfa79", agentSessionTitle: "   ")
                == "agy --resume c15cfa79"
        )
    }

    @Test
    func synthesizedExecutionStatusShowsForAgyAndYieldsToNativeGlyphs() {
        #expect(
            VerticalTabRail.synthesizedExecutionStatus(
                for: "agy --dangerously-skip-permissions",
                agentExecutionStatus: .working
            ) == .working
        )
        #expect(
            VerticalTabRail.synthesizedExecutionStatus(
                for: "🔔 agy --resume c15cfa79",
                agentExecutionStatus: .waiting
            ) == .waiting
        )
        #expect(
            VerticalTabRail.synthesizedExecutionStatus(
                for: "dev@example.test:/workspace",
                agentExecutionStatus: .working
            ) == .working
        )
        #expect(
            VerticalTabRail.synthesizedExecutionStatus(
                for: "agy --dangerously-skip-permissions",
                agentExecutionStatus: nil
            ) == nil
        )
        // Native Claude, Codex, and Cursor status indicators (including explicit Ready)
        // must never be doubled or overridden with a synthesized spinner.
        for nativeTitle in [
            "⠂ Claude Code",
            "✳ Claude Code",
            "⠋ codex",
            "New Message Summary - ⏳ Working ..·",
            "New Message Summary - 🔐 Waiting for confirmation",
            "Resolve Live Replay Conflicts - ✅ Ready",
            "Resolve Live Replay Conflicts - ✅ Ready (wt)",
            "🔔 Resolve Live Replay Conflicts - ✅ Ready",
            "dev@example.test:Resolve Live Replay Conflicts - ✅ Ready",
        ] {
            #expect(
                VerticalTabRail.synthesizedExecutionStatus(
                    for: nativeTitle,
                    agentExecutionStatus: .working
                ) == nil
            )
        }

        #expect(
            VerticalTabRail.titlebarTitle(
                workingDirectory: "/tmp/project",
                title: "Resolve Live Replay Conflicts - ✅ Ready",
                agentExecutionStatus: .working,
                statusFrameIndex: 2
            ) == "/tmp/project -> Resolve Live Replay Conflicts"
        )
    }

    @MainActor
    @Test
    func agentStatusSpinnerClockStartsAndStopsWithConsumers() {
        let clock = AgentStatusSpinnerClock(reduceMotionProvider: { false })
        let first = UUID()
        let second = UUID()

        #expect(!clock.isRunning)
        #expect(clock.activeConsumerCount == 0)

        clock.addConsumer(first)
        #expect(clock.isRunning)
        #expect(clock.activeConsumerCount == 1)

        clock.addConsumer(second)
        #expect(clock.isRunning)
        #expect(clock.activeConsumerCount == 2)

        clock.removeConsumer(first)
        #expect(clock.isRunning)
        #expect(clock.activeConsumerCount == 1)

        clock.removeConsumer(second)
        #expect(!clock.isRunning)
        #expect(clock.activeConsumerCount == 0)
        #expect(clock.frameIndex == 0)

        let reducedMotionClock = AgentStatusSpinnerClock(reduceMotionProvider: { true })
        reducedMotionClock.addConsumer(first)
        #expect(!reducedMotionClock.isRunning)
        reducedMotionClock.removeConsumer(first)
    }

    @Test
    func rightSidebarDragWidthAccountsForLeadingRailAndClamps() {
        // Without a left sidebar, pointer at x=696 in a 1000pt window gives 300pt (minus 4pt handle half).
        #expect(RightSidebarLayout.dragWidth(pointerX: 696, containerWidth: 1000) == 300)
        // Clamped to minimum when dragged near the trailing edge.
        #expect(RightSidebarLayout.dragWidth(pointerX: 950, containerWidth: 1000) == 200)
        // Clamped to maxExpandedWidth when plenty of room remains.
        #expect(RightSidebarLayout.dragWidth(pointerX: 100, containerWidth: 1200) == 640)
        // Respects leading rail width + 120pt minimum remaining terminal width:
        // 1000 - 300 (left rail) - 120 (min terminal) = 580pt upper cap.
        #expect(
            RightSidebarLayout.dragWidth(
                pointerX: 200,
                containerWidth: 1000,
                leadingOccupiedWidth: 300
            ) == 580
        )
    }

    @Test
    func leftSidebarOccupiedWidthMatchesExpandedAndCollapsedStates() {
        let suiteName = "VerticalTabRailTests.occupied.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(
            VerticalTabRailLayout.currentOccupiedWidth(isExpanded: false, userDefaults: defaults)
                == VerticalTabRailLayout.compactWidth + 1
        )
        #expect(
            VerticalTabRailLayout.currentOccupiedWidth(isExpanded: true, userDefaults: defaults)
                == VerticalTabRailLayout.defaultWidth + Double(SidebarResizeHandle.totalWidth)
        )

        defaults.set(240.0, forKey: VerticalTabRailLayout.widthDefaultsKey)
        #expect(
            VerticalTabRailLayout.currentOccupiedWidth(isExpanded: true, userDefaults: defaults)
                == 240.0 + Double(SidebarResizeHandle.totalWidth)
        )
    }

    @Test
    func deferredResizeOverlayEstimatesLiveGridWithoutPtyUpdate() {
        let surfaceSize = ghostty_surface_size_s(
            columns: 100,
            rows: 40,
            width_px: 1608,
            height_px: 1288,
            cell_width_px: 16,
            cell_height_px: 32
        )
        let cellSize = CGSize(width: 8, height: 16)

        // When not interactively resizing, report the exact core surface dimensions.
        let settled = Ghostty.SurfaceResizeOverlay.displayedGridSize(
            geoSize: CGSize(width: 644, height: 644),
            surfaceSize: surfaceSize,
            cellSize: cellSize,
            isInteractiveResizing: false
        )
        #expect(settled.columns == 100)
        #expect(settled.rows == 40)

        // During interactive drag, estimate live grid dimensions from geoSize.
        let narrowed = Ghostty.SurfaceResizeOverlay.displayedGridSize(
            geoSize: CGSize(width: 644, height: 644),
            surfaceSize: surfaceSize,
            cellSize: cellSize,
            isInteractiveResizing: true
        )
        #expect(narrowed.columns == 80)
        #expect(narrowed.rows == 40)

        let widened = Ghostty.SurfaceResizeOverlay.displayedGridSize(
            geoSize: CGSize(width: 964, height: 804),
            surfaceSize: surfaceSize,
            cellSize: cellSize,
            isInteractiveResizing: true
        )
        #expect(widened.columns == 120)
        #expect(widened.rows == 50)
    }

    @Test
    func surfaceScrollViewPinsTopLeftOriginDuringDeferredResize() {
        let normal = SurfaceScrollView.pinnedSurfaceOrigin(
            visibleRect: CGRect(x: 0, y: 120, width: 800, height: 500),
            surfaceSize: CGSize(width: 800, height: 600),
            isDeferringResize: false
        )
        #expect(normal == CGPoint(x: 0, y: 120))

        // Shrinking vertically (visible height 500 < frozen surface height 600):
        // top edge (origin.y + 600) stays pinned to visibleRect.maxY (620).
        let shrunk = SurfaceScrollView.pinnedSurfaceOrigin(
            visibleRect: CGRect(x: 0, y: 120, width: 800, height: 500),
            surfaceSize: CGSize(width: 800, height: 600),
            isDeferringResize: true
        )
        #expect(shrunk == CGPoint(x: 0, y: 20))
        #expect(shrunk.y + 600 == 620)

        // Growing vertically (visible height 700 > frozen surface height 600):
        // top edge stays pinned to visibleRect.maxY (820), exposing bottom padding.
        let grown = SurfaceScrollView.pinnedSurfaceOrigin(
            visibleRect: CGRect(x: 0, y: 120, width: 800, height: 700),
            surfaceSize: CGSize(width: 800, height: 600),
            isDeferringResize: true
        )
        #expect(grown == CGPoint(x: 0, y: 220))
        #expect(grown.y + 600 == 820)
    }

    @Test
    func canonicalPathCacheResolvesAndInvalidates() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-canonical-cache-\(UUID().uuidString)", isDirectory: true)
        let realDir = root.appendingPathComponent("real", isDirectory: true)
        let linkDir = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)
        defer { try? FileManager.default.removeItem(at: root) }

        let linkPath = linkDir.path(percentEncoded: false)
        let expectedReal = WorkspaceProject.trimmedPath(for: realDir.resolvingSymlinksInPath())

        WorkspaceCanonicalPathCache.shared.invalidate(path: linkPath)
        #expect(WorkspaceCanonicalPathCache.shared.canonicalPath(for: linkPath) == expectedReal)
        // Second lookup serves cached result.
        #expect(WorkspaceCanonicalPathCache.shared.canonicalPath(for: linkPath) == expectedReal)

        WorkspaceCanonicalPathCache.shared.invalidate(path: linkPath)
        #expect(WorkspaceCanonicalPathCache.shared.canonicalPath(for: linkPath) == expectedReal)
    }

    @Test @MainActor
    func gitBranchObserverPreservesBranchAcrossTabSwitchHandoffAndEvictsAfterGrace() async throws {
        final class ResolveCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            func read() -> Int { lock.withLock { value } }
        }
        let resolveCounter = ResolveCounter()
        let observer = GitBranchObserver(cleanupGraceInterval: 0.08) { _ in
            resolveCounter.increment()
            return GitBranchResolver.BranchInfo(branch: "main", headPath: nil)
        }

        let repoPath = "/tmp/adeck-branch-handoff-\(UUID().uuidString)"
        let tabA = UUID()
        let tabB = UUID()

        observer.setPaths([repoPath], for: tabA)
        for _ in 0..<50 where observer.branchesByPath[repoPath] == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(observer.branchesByPath[repoPath] == "main")

        // Simulate Tab A hiding right before Tab B becomes visible in the same project.
        observer.setPaths([], for: tabA)
        #expect(observer.branchesByPath[repoPath] == "main")

        observer.setPaths([repoPath], for: tabB)
        #expect(observer.branchesByPath[repoPath] == "main")

        // Wait past the grace window; Tab B keeps the cached entry alive without reloading.
        try await Task.sleep(for: .milliseconds(130))
        #expect(observer.branchesByPath[repoPath] == "main")
        #expect(resolveCounter.read() == 1)

        // Once all subscribers leave, the entry is reclaimed after the grace interval.
        observer.removeSubscriber(tabB)
        #expect(observer.branchesByPath[repoPath] == "main")
        try await Task.sleep(for: .milliseconds(130))
        #expect(observer.branchesByPath[repoPath] == nil)
    }

    @Test @MainActor
    func commandKeyMonitorPreservesScopeAndHeldStateAcrossIntraGroupTabSwitch() async throws {
        let monitor = CommandKeyMonitor()
        monitor.acquire()
        monitor.acquire()
        #expect(monitor.isRunning)

        let windowA = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let windowB = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        windowA.tabbingMode = .preferred
        windowB.tabbingMode = .preferred
        windowA.addTabbedWindow(windowB, ordered: .above)

        let unrelatedWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        unrelatedWindow.tabbingMode = .disallowed

        let expectedGroupScope = CommandKeyMonitor.keyScope(for: windowA)
        #expect(expectedGroupScope == CommandKeyMonitor.keyScope(for: windowB))
        #expect(expectedGroupScope != CommandKeyMonitor.keyScope(for: unrelatedWindow))

        // Activate windowA while Command is held.
        monitor.handleWindowDidBecomeKey(windowA, commandHeldOverride: true)
        #expect(monitor.isCommandHeld)
        #expect(monitor.activeKeyScope == expectedGroupScope)

        // Simulate windowA resigning key immediately before windowB becomes key.
        monitor.scheduleKeyWindowReconcile(
            keyWindowProvider: { nil },
            commandHeldProvider: { false }
        )
        // Scope must stay intact during the synchronous handoff gap.
        #expect(monitor.activeKeyScope == expectedGroupScope)
        #expect(monitor.isCommandHeld)

        monitor.handleWindowDidBecomeKey(windowB, commandHeldOverride: true)
        try await Task.sleep(for: .milliseconds(30))
        #expect(monitor.activeKeyScope == expectedGroupScope)
        #expect(monitor.isCommandHeld)

        // Switching to a window outside the tab group updates the scope.
        monitor.handleWindowDidBecomeKey(unrelatedWindow, commandHeldOverride: true)
        #expect(monitor.activeKeyScope == CommandKeyMonitor.keyScope(for: unrelatedWindow))

        // Losing key focus altogether clears scope once the async reconcile runs.
        monitor.scheduleKeyWindowReconcile(
            keyWindowProvider: { nil },
            commandHeldProvider: { false }
        )
        try await Task.sleep(for: .milliseconds(30))
        #expect(monitor.activeKeyScope == .none)
        #expect(!monitor.isCommandHeld)

        // Application deactivation clears both immediately.
        monitor.handleWindowDidBecomeKey(windowA, commandHeldOverride: true)
        monitor.handleApplicationResignActive()
        #expect(monitor.activeKeyScope == .none)
        #expect(!monitor.isCommandHeld)

        // Monitor stays alive until the final lease is released.
        monitor.release()
        #expect(monitor.isRunning)
        monitor.release()
        #expect(!monitor.isRunning)
    }
}
