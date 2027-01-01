import AppKit
import AdeckHUD
import Foundation
import Testing
@testable import Adeck

@Suite("CommandShortcutHints")
struct CommandShortcutHintsTests {
    // MARK: - Pair Formatting

    @Test
    func combinePairMergesIdenticalModifierPrefix() {
        #expect(CommandShortcutFormatting.combinePair("⌘[", "⌘]") == "⌘[ / ]")
        #expect(CommandShortcutFormatting.combinePair("⇧⌘[", "⇧⌘]") == "⇧⌘[ / ]")
        #expect(CommandShortcutFormatting.combinePair("⌥⌘◀", "⌥⌘▶") == "⌥⌘◀ / ▶")
    }

    @Test
    func combinePairHandlesDifferentModifiersAndEdgeCases() {
        #expect(CommandShortcutFormatting.combinePair("⌃⇧⇥", "⌃⇥") == "⌃⇧⇥ / ⌃⇥")
        #expect(CommandShortcutFormatting.combinePair("⌘[", nil) == "⌘[")
        #expect(CommandShortcutFormatting.combinePair(nil, "⌘]") == "⌘]")
        #expect(CommandShortcutFormatting.combinePair("⌘[", "⌘[") == "⌘[")
        #expect(CommandShortcutFormatting.combinePair(nil, nil) == nil)
        #expect(CommandShortcutFormatting.combinePair("  ", "") == nil)
    }

    // MARK: - CommandKeyMonitor Debounce & Scope

    @Test @MainActor
    func commandKeyMonitorDelaysHintBarAndCancelsOnQuickChord() async throws {
        let monitor = CommandKeyMonitor(hintBarDelay: 0.05)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.tabbingMode = .disallowed

        // Quick chord: press Command, immediately hit a key before hintBarDelay elapses.
        monitor.handleWindowDidBecomeKey(window, commandHeldOverride: true)
        #expect(monitor.isActive(for: window))
        #expect(!monitor.isHintBarActive(for: window))

        monitor.handleKeyDownWhileCommandHeld()
        try await Task.sleep(for: .milliseconds(80))
        #expect(monitor.isActive(for: window))
        #expect(!monitor.isHintBarActive(for: window))

        // Release and hold intentionally past hintBarDelay.
        monitor.updateCommandHeld(false)
        #expect(!monitor.isActive(for: window))
        #expect(!monitor.isHintBarActive(for: window))

        monitor.updateCommandHeld(true)
        #expect(monitor.isActive(for: window))
        #expect(!monitor.isHintBarActive(for: window))

        try await Task.sleep(for: .milliseconds(80))
        #expect(monitor.isHintBarActive(for: window))

        // Once visible, stepping through shortcuts while holding Command keeps the bar visible.
        monitor.handleKeyDownWhileCommandHeld()
        #expect(monitor.isHintBarActive(for: window))

        // Resign clears both immediately.
        monitor.handleApplicationResignActive()
        #expect(!monitor.isActive(for: window))
        #expect(!monitor.isHintBarActive(for: window))
    }

    // MARK: - Main-Window Contextual Shortcut Builder

    @Test
    func terminalModeShowsLiveAgentAndSplitAndTabShortcutsHonestly() {
        let bindings = MainWindowCommandShortcutBindings()
        let context = MainWindowCommandShortcutContext(
            mode: .terminal,
            tabCount: 3,
            splitCount: 2,
            isSurfaceZoomed: false,
            hasOpenToolTabs: true,
            showsLeftRail: true,
            visualAgentToggleMode: .canSwitchToVisual
        )

        let items = MainWindowCommandShortcutBuilder.items(for: context, bindings: bindings)
        let shortcutsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })

        #expect(shortcutsByID["toggle-visual-agent"]?.shortcut == "⇧⌘E")
        #expect(shortcutsByID["toggle-visual-agent"]?.isHighlighted == true)
        #expect(shortcutsByID["switch-split-or-tool-tab"]?.shortcut == "⌘[ / ]")
        #expect(shortcutsByID["switch-window-tab"]?.shortcut == "⇧⌘[ / ]")
        #expect(shortcutsByID["toggle-split-zoom"]?.shortcut == "⇧⌘⏎")
        #expect(shortcutsByID["split-right"]?.shortcut == "⌘D")
        #expect(shortcutsByID["command-palette"]?.shortcut == "⇧⌘P")
        #expect(shortcutsByID["find"]?.shortcut == "⌘F")
        // Left rail already displays New Agent / New Tab inline when visible.
        #expect(shortcutsByID["new-agent"] == nil)
        #expect(shortcutsByID["new-tab"] == nil)
    }

    @Test
    func terminalModeOmitsInactiveAndUnboundShortcuts() {
        var bindings = MainWindowCommandShortcutBindings()
        bindings.splitRight = nil
        bindings.commandPalette = nil
        bindings.find = nil

        let context = MainWindowCommandShortcutContext(
            mode: .terminal,
            tabCount: 1,
            splitCount: 1,
            isSurfaceZoomed: false,
            hasOpenToolTabs: false,
            showsLeftRail: false,
            visualAgentToggleMode: .hidden
        )

        let items = MainWindowCommandShortcutBuilder.items(for: context, bindings: bindings)
        let ids = items.map(\.id)

        #expect(!ids.contains("toggle-visual-agent"))
        #expect(!ids.contains("switch-split-or-tool-tab"))
        #expect(!ids.contains("switch-window-tab"))
        #expect(!ids.contains("toggle-split-zoom"))
        #expect(!ids.contains("split-right"))
        #expect(!ids.contains("command-palette"))
        #expect(!ids.contains("find"))
        // Without a left rail, New Agent & New Tab are surfaced in the bar.
        #expect(ids == ["new-agent", "new-tab"])
    }

    @Test
    func embeddedToolTabAndVisualAgentAndDaemonModesExposeExactWiredShortcuts() {
        let bindings = MainWindowCommandShortcutBindings()

        let toolItems = MainWindowCommandShortcutBuilder.items(
            for: MainWindowCommandShortcutContext(
                mode: .embeddedToolTab(canSearch: true, isDeckSplit: true),
                tabCount: 2,
                splitCount: 1,
                isSurfaceZoomed: false,
                hasOpenToolTabs: true,
                showsLeftRail: true,
                visualAgentToggleMode: .hidden
            ),
            bindings: bindings
        )
        #expect(toolItems.map(\.shortcut) == ["⌘[ / ]", "⇧⌘⏎", "⌘F", "⌘W"])

        let visualReturnableItems = MainWindowCommandShortcutBuilder.items(
            for: MainWindowCommandShortcutContext(
                mode: .visualAgentSession(canReturnToTerminal: true),
                tabCount: 2,
                splitCount: 1,
                isSurfaceZoomed: false,
                hasOpenToolTabs: false,
                showsLeftRail: true,
                visualAgentToggleMode: .canSwitchToTerminal
            ),
            bindings: bindings
        )
        #expect(visualReturnableItems.map(\.shortcut) == ["⇧⌘E", "⇧⌘[ / ]", "⌘F"])
        #expect(visualReturnableItems.first?.isHighlighted == true)

        let creationItems = MainWindowCommandShortcutBuilder.items(
            for: MainWindowCommandShortcutContext(
                mode: .visualAgentCreation,
                tabCount: 1,
                splitCount: 1,
                isSurfaceZoomed: false,
                hasOpenToolTabs: false,
                showsLeftRail: true,
                visualAgentToggleMode: .hidden
            ),
            bindings: bindings
        )
        #expect(creationItems.map(\.shortcut) == ["⌘W"])

        let daemonItems = MainWindowCommandShortcutBuilder.items(
            for: MainWindowCommandShortcutContext(
                mode: .adeckDaemonChat,
                tabCount: 2,
                splitCount: 1,
                isSurfaceZoomed: false,
                hasOpenToolTabs: false,
                showsLeftRail: true,
                visualAgentToggleMode: .hidden
            ),
            bindings: bindings
        )
        #expect(daemonItems.map(\.shortcut) == ["⇧⌘[ / ]", "⌘F", "⌘⏎"])
    }

    // MARK: - Split & Embedded Tool Tab Navigation Resolver

    @Test
    func unifiedResolverAssignsBracketBadgesForTwoAndThreeTabs() {
        let toolA = UUID()
        let toolB = UUID()
        let split1 = UUID()

        // 2-tab cycle: Terminal <-> ToolA
        let twoEntries: [TerminalTabSplitOrder<EmbeddedToolTabSlotID, UUID>.Entry] = [
            .init(tabID: .terminal, splits: [split1]),
            .init(tabID: .tool(toolA), splits: []),
        ]
        let fromTerminal = SplitAndToolTabShortcutResolver.resolveUnified(
            entries: twoEntries,
            currentTab: .terminal,
            currentSplit: split1,
            previousShortcut: "⌘[",
            nextShortcut: "⌘]"
        )
        #expect(fromTerminal.tabBadges[.terminal] == nil)
        #expect(fromTerminal.tabBadges[.tool(toolA)] == "⌘[ / ]")
        #expect(fromTerminal.terminalSplitBadges.isEmpty)

        // 3-tab cycle: Terminal -> ToolA (active) -> ToolB
        let threeEntries: [TerminalTabSplitOrder<EmbeddedToolTabSlotID, UUID>.Entry] = [
            .init(tabID: .terminal, splits: [split1]),
            .init(tabID: .tool(toolA), splits: []),
            .init(tabID: .tool(toolB), splits: []),
        ]
        let fromMiddle = SplitAndToolTabShortcutResolver.resolveUnified(
            entries: threeEntries,
            currentTab: .tool(toolA),
            currentSplit: nil,
            previousShortcut: "⌘[",
            nextShortcut: "⌘]"
        )
        #expect(fromMiddle.tabBadges[.terminal] == "⌘[")
        #expect(fromMiddle.tabBadges[.tool(toolA)] == nil)
        #expect(fromMiddle.tabBadges[.tool(toolB)] == "⌘]")
    }

    @Test
    func unifiedResolverHandlesMixedTerminalSplitsAndToolTabs() {
        let split1 = UUID()
        let split2 = UUID()
        let toolA = UUID()

        let entries: [TerminalTabSplitOrder<EmbeddedToolTabSlotID, UUID>.Entry] = [
            .init(tabID: .terminal, splits: [split1, split2]),
            .init(tabID: .tool(toolA), splits: []),
        ]

        // On split1: previous wraps to ToolA (⌘[), next advances to split2 (⌘]).
        let fromSplit1 = SplitAndToolTabShortcutResolver.resolveUnified(
            entries: entries,
            currentTab: .terminal,
            currentSplit: split1,
            previousShortcut: "⌘[",
            nextShortcut: "⌘]"
        )
        #expect(fromSplit1.tabBadges[.tool(toolA)] == "⌘[")
        #expect(fromSplit1.terminalSplitBadges[split2] == "⌘]")
        #expect(fromSplit1.terminalSplitBadges[split1] == nil)

        // On split2: previous returns to split1 (⌘[), next advances to ToolA (⌘]).
        let fromSplit2 = SplitAndToolTabShortcutResolver.resolveUnified(
            entries: entries,
            currentTab: .terminal,
            currentSplit: split2,
            previousShortcut: "⌘[",
            nextShortcut: "⌘]"
        )
        #expect(fromSplit2.terminalSplitBadges[split1] == "⌘[")
        #expect(fromSplit2.tabBadges[.tool(toolA)] == "⌘]")
    }

    @Test
    func pureTerminalSplitResolverAssignsPreviousAndNextBadges() {
        let s1 = UUID()
        let s2 = UUID()
        let s3 = UUID()

        // 2 splits: unfocused pane gets combined pair.
        let two = SplitAndToolTabShortcutResolver.resolveTerminalSplitsOnly(
            orderedSplitIDs: [s1, s2],
            focusedSplitID: s1,
            previousShortcut: "⌘[",
            nextShortcut: "⌘]"
        )
        #expect(two[s1] == nil)
        #expect(two[s2] == "⌘[ / ]")

        // 3 splits focused on middle: s1 gets ⌘[, s3 gets ⌘].
        let three = SplitAndToolTabShortcutResolver.resolveTerminalSplitsOnly(
            orderedSplitIDs: [s1, s2, s3],
            focusedSplitID: s2,
            previousShortcut: "⌘[",
            nextShortcut: "⌘]"
        )
        #expect(three[s1] == "⌘[")
        #expect(three[s2] == nil)
        #expect(three[s3] == "⌘]")
    }
}
