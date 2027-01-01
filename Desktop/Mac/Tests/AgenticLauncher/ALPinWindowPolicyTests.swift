import AppKit
import Testing
@testable import Adeck

@Suite
struct ALPinWindowPolicyTests {
    @Test
    func keepsVisibleOnResignKeyOnlyWhenPinnedInTerminalOrDialogOpen() {
        #expect(!ALPinWindowPolicy.shouldKeepVisibleOnResignKey(
            isPresentingDialog: false,
            hasAttachedSheet: false,
            showingTerminal: false,
            isTerminalPinnedOnTop: false
        ))
        #expect(!ALPinWindowPolicy.shouldKeepVisibleOnResignKey(
            isPresentingDialog: false,
            hasAttachedSheet: false,
            showingTerminal: true,
            isTerminalPinnedOnTop: false
        ))
        #expect(!ALPinWindowPolicy.shouldKeepVisibleOnResignKey(
            isPresentingDialog: false,
            hasAttachedSheet: false,
            showingTerminal: false,
            isTerminalPinnedOnTop: true
        ))
        #expect(ALPinWindowPolicy.shouldKeepVisibleOnResignKey(
            isPresentingDialog: false,
            hasAttachedSheet: false,
            showingTerminal: true,
            isTerminalPinnedOnTop: true
        ))
        #expect(ALPinWindowPolicy.shouldKeepVisibleOnResignKey(
            isPresentingDialog: true,
            hasAttachedSheet: false,
            showingTerminal: false,
            isTerminalPinnedOnTop: false
        ))
        #expect(ALPinWindowPolicy.shouldKeepVisibleOnResignKey(
            isPresentingDialog: false,
            hasAttachedSheet: true,
            showingTerminal: false,
            isTerminalPinnedOnTop: false
        ))
    }

    @Test
    func elevatesPanelLevelOnlyWhileTerminalIsPinned() {
        #expect(ALPinWindowPolicy.panelLevel(showingTerminal: false, isTerminalPinnedOnTop: false) == .floating)
        #expect(ALPinWindowPolicy.panelLevel(showingTerminal: true, isTerminalPinnedOnTop: false) == .floating)
        #expect(ALPinWindowPolicy.panelLevel(showingTerminal: false, isTerminalPinnedOnTop: true) == .floating)
        #expect(ALPinWindowPolicy.panelLevel(showingTerminal: true, isTerminalPinnedOnTop: true) == .statusBar)
    }

    @Test
    func directoryPickerStaysAbovePinnedPanel() {
        #expect(ALPinWindowPolicy.directoryPickerLevel(for: .floating) == .modalPanel)
        let pinnedPickerLevel = ALPinWindowPolicy.directoryPickerLevel(for: .statusBar)
        #expect(pinnedPickerLevel.rawValue > NSWindow.Level.statusBar.rawValue)
    }
}
