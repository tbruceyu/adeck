#if os(macOS)
import AppKit
import AdeckHUD
import Foundation
import SwiftUI
import Testing
@testable import Adeck

@Suite
struct EmbeddedToolTabsTests {
    typealias Order = TerminalTabSplitOrder<EmbeddedToolTabSlotID, String>

    @Test
    func forwardNavigationCyclesCurrentWindowSplitsBeforeTopToolTabs() {
        let fileA = UUID()
        let gitLog = UUID()
        let entries: [Order.Entry] = [
            .init(tabID: .terminal, splits: ["S1", "S2"]),
            .init(tabID: .tool(fileA), splits: []),
            .init(tabID: .tool(gitLog), splits: []),
        ]

        #expect(
            Order.nextSlot(entries: entries, currentTab: .terminal, currentSplit: "S1", direction: .next)
                == .split(.terminal, "S2")
        )
        #expect(
            Order.nextSlot(entries: entries, currentTab: .terminal, currentSplit: "S2", direction: .next)
                == .tab(.tool(fileA))
        )
        #expect(
            Order.nextSlot(entries: entries, currentTab: .tool(fileA), currentSplit: nil, direction: .next)
                == .tab(.tool(gitLog))
        )
        #expect(
            Order.nextSlot(entries: entries, currentTab: .tool(gitLog), currentSplit: nil, direction: .next)
                == .split(.terminal, "S1")
        )
    }

    @Test
    func backwardNavigationEntersTerminalAtLastSplit() {
        let fileA = UUID()
        let gitLog = UUID()
        let entries: [Order.Entry] = [
            .init(tabID: .terminal, splits: ["S1", "S2"]),
            .init(tabID: .tool(fileA), splits: []),
            .init(tabID: .tool(gitLog), splits: []),
        ]

        #expect(
            Order.nextSlot(entries: entries, currentTab: .tool(fileA), currentSplit: nil, direction: .previous)
                == .split(.terminal, "S2")
        )
        #expect(
            Order.nextSlot(entries: entries, currentTab: .terminal, currentSplit: "S2", direction: .previous)
                == .split(.terminal, "S1")
        )
        #expect(
            Order.nextSlot(entries: entries, currentTab: .terminal, currentSplit: "S1", direction: .previous)
                == .tab(.tool(gitLog))
        )
    }

    @Test
    func singleTerminalWithoutSplitsOrToolTabsReturnsNil() {
        let entries: [Order.Entry] = [
            .init(tabID: .terminal, splits: ["S1"]),
        ]
        #expect(Order.nextSlot(entries: entries, currentTab: .terminal, currentSplit: "S1", direction: .next) == nil)
        #expect(Order.nextSlot(entries: entries, currentTab: .terminal, currentSplit: "S1", direction: .previous) == nil)
    }

    @Test
    func layoutTreeSplitsClampsRatioEqualizesAndCollapsesCleanly() {
        let g1 = UUID()
        let g2 = UUID()
        let g3 = UUID()

        let root: EmbeddedToolTabLayoutNode = .leaf(g1)
        let splitRight = root.splitting(targetGroupID: g1, newGroupID: g2, zone: .right)
        #expect(splitRight.isSplit)
        #expect(splitRight.leafGroupIDs == [g1, g2])

        // Split g2 vertically (g3 on top of g2)
        let nested = splitRight.splitting(targetGroupID: g2, newGroupID: g3, zone: .top)
        #expect(nested.leafGroupIDs == [g1, g3, g2])
        #expect(nested.siblingGroupID(of: g3) == g1)

        if case .split(let topSplitID, _, _, _, _) = nested {
            let clamped = nested.updatingRatio(splitID: topSplitID, ratio: 0.99)
            if case .split(_, _, _, _, let r) = clamped {
                #expect(r == EmbeddedToolTabLayoutNode.maxRatio)
            } else {
                Issue.record("Expected split root")
            }
            let equalized = clamped.equalizing(splitID: topSplitID)
            if case .split(_, _, _, _, let r) = equalized {
                #expect(r == 0.5)
            }
        }

        // Removing g3 collapses nested split back to [g1, g2]
        let afterRemove = nested.removing(groupID: g3)
        #expect(afterRemove?.leafGroupIDs == [g1, g2])

        // Removing g2 collapses back to single leaf g1
        let single = afterRemove?.removing(groupID: g2)
        #expect(single == .leaf(g1))
    }

    @Test
    func dropZoneDetectsEdgesAndOptionalCenter() {
        let size = CGSize(width: 200, height: 200)
        #expect(EmbeddedToolTabDropZone.calculate(at: CGPoint(x: 100, y: 100), in: size, allowCenter: true) == .center)
        #expect(EmbeddedToolTabDropZone.calculate(at: CGPoint(x: 10, y: 100), in: size, allowCenter: true) == .left)
        #expect(EmbeddedToolTabDropZone.calculate(at: CGPoint(x: 190, y: 100), in: size, allowCenter: true) == .right)
        #expect(EmbeddedToolTabDropZone.calculate(at: CGPoint(x: 100, y: 10), in: size, allowCenter: true) == .top)
        #expect(EmbeddedToolTabDropZone.calculate(at: CGPoint(x: 100, y: 190), in: size, allowCenter: true) == .bottom)
        #expect(EmbeddedToolTabDropZone.calculate(at: CGPoint(x: 120, y: 100), in: size, allowCenter: false) == .right)
    }

    @Test
    @MainActor
    func deckDeduplicatesAndFallsBackToTerminalOnClose() {
        let deck = EmbeddedToolTabDeck()
        #expect(!deck.hasOpenTabs)
        #expect(deck.isTerminalVisible)
        #expect(deck.activeTabID == nil)

        let first = deck.openOrActivate(
            kind: .agentSessionHistory,
            deduplicationKey: "history",
            initialTitle: "Session History"
        ) { _ in }
        #expect(deck.tabs.count == 1)
        #expect(deck.activeTabID == first.id)
        #expect(!deck.isTerminalVisible)

        let reused = deck.openOrActivate(
            kind: .agentSessionHistory,
            deduplicationKey: "history",
            initialTitle: "Session History"
        ) { _ in }
        #expect(reused.id == first.id)
        #expect(deck.tabs.count == 1)

        let second = deck.openOrActivate(
            kind: .tokenUsage,
            deduplicationKey: "usage",
            initialTitle: "Token Usage"
        ) { _ in }
        #expect(deck.tabs.count == 2)
        #expect(deck.activeTabID == second.id)

        #expect(deck.closeActiveToolTab(confirmIfDirty: false))
        #expect(deck.tabs.count == 1)
        #expect(deck.activeTabID == first.id)

        #expect(deck.closeActiveToolTab(confirmIfDirty: false))
        #expect(deck.tabs.isEmpty)
        #expect(deck.activeTabID == nil)
        #expect(deck.isTerminalVisible)
        #expect(!deck.closeActiveToolTab(confirmIfDirty: false))
    }

    @Test
    @MainActor
    func splitRightShowsTerminalAndToolSideBySideWithSmartPlacement() {
        let deck = EmbeddedToolTabDeck()
        let termGroupID = deck.terminalGroupID

        let first = deck.openOrActivate(
            kind: .agentSessionHistory,
            deduplicationKey: "history",
            initialTitle: "History"
        ) { _ in }
        #expect(!deck.isTerminalVisible)

        // Split first tool tab to the right: Left = Terminal, Right = History
        #expect(deck.splitTab(first.id, direction: .right))
        #expect(deck.isSplit)
        #expect(deck.isTerminalVisible)
        #expect(deck.visibleToolTabIDs == [first.id])
        let rightGroupID = deck.groupID(containing: first.id)
        #expect(rightGroupID != nil)
        #expect(rightGroupID != termGroupID)

        // Focus Terminal on the left, then open a new tool tab -> smart placement
        // routes it into the right tool pane so Terminal stays visible on the left!
        deck.selectTerminal()
        #expect(deck.focusedGroupID == termGroupID)
        let second = deck.openOrActivate(
            kind: .tokenUsage,
            deduplicationKey: "usage",
            initialTitle: "Usage"
        ) { _ in }
        #expect(deck.groupID(containing: second.id) == rightGroupID)
        #expect(deck.isTerminalVisible)
        #expect(deck.visibleToolTabIDs == [second.id])
    }

    @Test
    @MainActor
    func closingLastTabInUnfocusedSplitPreservesActiveFocus() {
        let deck = EmbeddedToolTabDeck()
        let termGroupID = deck.terminalGroupID

        let first = deck.openOrActivate(
            kind: .agentSessionHistory,
            deduplicationKey: "history",
            initialTitle: "History"
        ) { _ in }
        #expect(deck.splitTab(first.id, direction: .right))
        let rightGroupID = deck.groupID(containing: first.id)!

        // Focus Terminal on the left
        deck.focusGroup(termGroupID)
        #expect(deck.focusedGroupID == termGroupID)

        // Close the sole tab in the UNFOCUSED right pane -> right pane collapses,
        // focus stays cleanly on Terminal without stealing focus (Orca #59885 guard).
        #expect(deck.closeTab(first.id, confirmIfDirty: false))
        #expect(!deck.isSplit)
        #expect(deck.groups[rightGroupID] == nil)
        #expect(deck.focusedGroupID == termGroupID)
        #expect(deck.isTerminalVisible)
    }

    @Test
    @MainActor
    func zoomAndMergeAllSplitsPreserveTabsAndVisibility() {
        let deck = EmbeddedToolTabDeck()
        let first = deck.openOrActivate(
            kind: .agentSessionHistory,
            deduplicationKey: "history",
            initialTitle: "History"
        ) { _ in }
        #expect(deck.splitTab(first.id, direction: .right))
        let rightGroupID = deck.groupID(containing: first.id)!

        // Zoom right pane -> Terminal temporarily hidden
        deck.toggleZoom(groupID: rightGroupID)
        #expect(deck.zoomedGroupID == rightGroupID)
        #expect(!deck.isTerminalVisible)
        #expect(deck.visibleToolTabIDs == [first.id])

        // Restore zoom -> both visible again
        deck.toggleZoom(groupID: rightGroupID)
        #expect(deck.zoomedGroupID == nil)
        #expect(deck.isTerminalVisible)

        // Merge all splits -> single unified top tab bar keeping History intact
        deck.mergeAllSplits()
        #expect(!deck.isSplit)
        #expect(deck.tabs.map(\.id) == [first.id])
    }

    @Test
    @MainActor
    func deckCyclesTopTabsIncludingPinnedTerminal() {
        let deck = EmbeddedToolTabDeck()
        let first = deck.openOrActivate(
            kind: .agentSessionHistory,
            deduplicationKey: "history",
            initialTitle: "History"
        ) { _ in }
        let second = deck.openOrActivate(
            kind: .tokenUsage,
            deduplicationKey: "usage",
            initialTitle: "Usage"
        ) { _ in }

        #expect(deck.activeTabID == second.id)
        deck.selectRelativeTopTab(delta: 1)
        #expect(deck.activeTabID == nil)
        deck.selectRelativeTopTab(delta: 1)
        #expect(deck.activeTabID == first.id)
        deck.selectRelativeTopTab(delta: -1)
        #expect(deck.activeTabID == nil)
    }

    @Test
    @MainActor
    func closingActiveTabReturnsToLastVisitedTabWhenConfiguredAsMRU() {
        let deck = EmbeddedToolTabDeck()
        deck.tabCloseReturnOrderProvider = { .lastVisited }

        let sessionA = deck.openOrActivate(
            kind: .agentSessionHistory,
            deduplicationKey: "session-a",
            initialTitle: "Session A"
        ) { _ in }
        let sessionB = deck.openOrActivate(
            kind: .tokenUsage,
            deduplicationKey: "session-b",
            initialTitle: "Session B"
        ) { _ in }

        // User returns to Session A, then opens File C from Session A (appended at far right).
        deck.selectTab(sessionA.id)
        #expect(deck.activeTabID == sessionA.id)

        let fileC = deck.openOrActivate(
            kind: .filePreview,
            deduplicationKey: "file-c",
            initialTitle: "File C"
        ) { _ in }
        #expect(deck.tabs.map(\.id) == [sessionA.id, sessionB.id, fileC.id])
        #expect(deck.activeTabID == fileC.id)

        // Closing File C must return to Session A (last visited), NOT adjacent Session B.
        #expect(deck.closeTab(fileC.id, confirmIfDirty: false))
        #expect(deck.activeTabID == sessionA.id)

        // Returning to Terminal, opening File D, then closing File D returns to Terminal
        // even though Session A and Session B remain open.
        deck.selectTerminal()
        #expect(deck.activeTabID == nil)
        #expect(deck.isTerminalVisible)

        let fileD = deck.openOrActivate(
            kind: .filePreview,
            deduplicationKey: "file-d",
            initialTitle: "File D"
        ) { _ in }
        #expect(deck.activeTabID == fileD.id)

        #expect(deck.closeTab(fileD.id, confirmIfDirty: false))
        #expect(deck.activeTabID == nil)
        #expect(deck.isTerminalVisible)

        // Closing Session A while active returns to Session B (prior remaining visit).
        deck.selectTab(sessionB.id)
        deck.selectTab(sessionA.id)
        #expect(deck.closeTab(sessionA.id, confirmIfDirty: false))
        #expect(deck.activeTabID == sessionB.id)
    }

    @Test
    @MainActor
    func closingActiveTabUsesAdjacentOrderWhenConfiguredAsNatural() {
        let deck = EmbeddedToolTabDeck()
        deck.tabCloseReturnOrderProvider = { .natural }

        let sessionA = deck.openOrActivate(
            kind: .agentSessionHistory,
            deduplicationKey: "session-a",
            initialTitle: "Session A"
        ) { _ in }
        let sessionB = deck.openOrActivate(
            kind: .tokenUsage,
            deduplicationKey: "session-b",
            initialTitle: "Session B"
        ) { _ in }

        // Switch to Session A, then open File C at the far right.
        deck.selectTab(sessionA.id)
        let fileC = deck.openOrActivate(
            kind: .filePreview,
            deduplicationKey: "file-c",
            initialTitle: "File C"
        ) { _ in }
        #expect(deck.tabs.map(\.id) == [sessionA.id, sessionB.id, fileC.id])

        // In natural order, closing File C activates adjacent Session B.
        #expect(deck.closeTab(fileC.id, confirmIfDirty: false))
        #expect(deck.activeTabID == sessionB.id)
    }

    @Test
    @MainActor
    func switchingTabsRetainsWarmHostingViewAndReclaimsOnSuspendOrClose() {
        let deck = EmbeddedToolTabDeck()
        deck.tabCloseReturnOrderProvider = { .lastVisited }

        let sessionA = deck.openOrActivate(
            kind: .agentSessionHistory,
            deduplicationKey: "session-a",
            initialTitle: "Session A"
        ) { _ in }
        #expect(sessionA.isVisibleInPane)
        #expect(sessionA.isFocusedInPane)

        let viewA = sessionA.ensureHostingView(deck: deck)
        #expect(sessionA.cachedHostingView === viewA)

        // Open a second tab: Session A becomes hidden/inactive, but keeps its
        // cached hosting view instance intact instead of destroying it.
        let fileB = deck.openOrActivate(
            kind: .filePreview,
            deduplicationKey: "file-b",
            initialTitle: "File B"
        ) { _ in }
        #expect(!sessionA.isVisibleInPane)
        #expect(!sessionA.isFocusedInPane)
        #expect(fileB.isVisibleInPane)
        #expect(fileB.isFocusedInPane)
        #expect(sessionA.cachedHostingView === viewA)

        // Switching to Terminal hides all tool tabs while keeping Session A warm.
        deck.selectTerminal()
        #expect(!sessionA.isVisibleInPane)
        #expect(!fileB.isVisibleInPane)
        #expect(sessionA.cachedHostingView === viewA)

        // Returning to Session A reuses the exact same hosting view instance.
        deck.selectTab(sessionA.id)
        #expect(sessionA.isVisibleInPane)
        #expect(sessionA.isFocusedInPane)
        #expect(sessionA.ensureHostingView(deck: deck) === viewA)

        // Suspending an inactive tab releases its cached hosting view cleanly.
        deck.selectTab(fileB.id)
        #expect(sessionA.suspend())
        #expect(sessionA.isSuspended)
        #expect(sessionA.cachedHostingView == nil)

        // Closing File B tears down its hosting view too.
        _ = fileB.ensureHostingView(deck: deck)
        #expect(fileB.cachedHostingView != nil)
        #expect(deck.closeTab(fileB.id, confirmIfDirty: false))
        #expect(fileB.cachedHostingView == nil)
    }

    @Test
    func tabPaletteAdaptsToDarkWarmThemeWithoutBlueCast() throws {
        let gruvboxBg = Color(red: 0x28 / 255.0, green: 0x28 / 255.0, blue: 0x28 / 255.0)
        let gruvboxFg = Color(red: 0xEB / 255.0, green: 0xDB / 255.0, blue: 0xB2 / 255.0)

        let palette = EmbeddedToolTabPalette.resolve(
            themeBackground: gruvboxBg,
            themeForeground: gruvboxFg,
            colorScheme: .dark
        )

        #expect(palette.isDark)
        let bar = try #require(NSColor(palette.barBg).usingColorSpace(.sRGB))
        let active = try #require(NSColor(palette.activeTabBg).usingColorSpace(.sRGB))
        // Elevated active tab must be brighter than the recessed bar strip and preserve warm hue.
        #expect(active.luminance > bar.luminance)
        #expect(active.redComponent >= active.blueComponent)
        #expect(bar.redComponent >= bar.blueComponent)
    }

    @Test
    func tabPaletteAdaptsToLightThemeWithElevatedActiveCard() throws {
        let solarizedLightBg = Color(red: 0xFD / 255.0, green: 0xF6 / 255.0, blue: 0xE3 / 255.0)
        let solarizedLightFg = Color(red: 0x65 / 255.0, green: 0x7B / 255.0, blue: 0x83 / 255.0)

        let palette = EmbeddedToolTabPalette.resolve(
            themeBackground: solarizedLightBg,
            themeForeground: solarizedLightFg,
            colorScheme: .light
        )

        #expect(!palette.isDark)
        let bar = try #require(NSColor(palette.barBg).usingColorSpace(.sRGB))
        let active = try #require(NSColor(palette.activeTabBg).usingColorSpace(.sRGB))
        #expect(active.luminance > bar.luminance)
    }

    @Test
    func tabPaletteFallsBackSafelyWhenThemePolarityMismatchesColorScheme() {
        let darkBg = Color(red: 0x1A / 255.0, green: 0x1B / 255.0, blue: 0x26 / 255.0)
        let darkFg = Color(red: 0xC0 / 255.0, green: 0xCA / 255.0, blue: 0xF5 / 255.0)

        let lightResolved = EmbeddedToolTabPalette.resolve(
            themeBackground: darkBg,
            themeForeground: darkFg,
            colorScheme: .light
        )

        #expect(!lightResolved.isDark)
        #expect(lightResolved.resolvedBaseBg.isLightColor)
        #expect(!lightResolved.resolvedBaseFg.isLightColor)
    }

    @Test
    func darkActiveTabStaysFlushWithTerminalCanvasAndAboveBarStrip() throws {
        let slateBg = Color(red: 0x1C / 255.0, green: 0x20 / 255.0, blue: 0x26 / 255.0)
        let slateFg = Color(red: 0xE6 / 255.0, green: 0xEB / 255.0, blue: 0xF2 / 255.0)

        let palette = EmbeddedToolTabPalette.resolve(
            themeBackground: slateBg,
            themeForeground: slateFg,
            colorScheme: .dark
        )

        let base = palette.resolvedBaseBg
        let bar = try #require(NSColor(palette.barBg).usingColorSpace(.sRGB))
        let hover = try #require(NSColor(palette.hoverTabBg).usingColorSpace(.sRGB))
        let active = try #require(NSColor(palette.activeTabBg).usingColorSpace(.sRGB))

        // Active tab stays nearly seamless with the terminal background (no bright gray pill)
        // while remaining clearly brighter than the recessed bar strip.
        #expect(active.luminance > bar.luminance)
        #expect(hover.luminance > bar.luminance)
        #expect(abs(active.luminance - base.luminance) < 0.025)
    }
}
#endif
