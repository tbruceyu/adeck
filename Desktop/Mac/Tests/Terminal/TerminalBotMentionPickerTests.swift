import AppKit
import Foundation
import Testing
@testable import Adeck

struct TerminalBotMentionPickerTests {
    @Test
    func shortcutMatchesCmdShiftAtAndCmdShiftTwoWithIME() {
        #expect(TerminalBotMentionShortcut.matches(
            modifiers: [.command, .shift],
            charactersIgnoringModifiers: "@",
            keyCode: TerminalBotMentionShortcut.ansiTwoKeyCode
        ))
        // Chinese Pinyin / non-US IME may report "2" or another character with ANSI keyCode 19.
        #expect(TerminalBotMentionShortcut.matches(
            modifiers: [.command, .shift],
            charactersIgnoringModifiers: "2",
            keyCode: TerminalBotMentionShortcut.ansiTwoKeyCode
        ))
        #expect(TerminalBotMentionShortcut.matches(
            modifiers: [.command, .shift],
            charactersIgnoringModifiers: "·",
            keyCode: TerminalBotMentionShortcut.ansiTwoKeyCode
        ))
        // JIS / layouts where '@' does not require Shift.
        #expect(TerminalBotMentionShortcut.matches(
            modifiers: [.command],
            charactersIgnoringModifiers: "@",
            keyCode: 33
        ))
    }

    @Test
    func shortcutDoesNotConflictWithTabSwitchOrTerminalControlKeys() {
        // Plain Cmd+2 is tab switching.
        #expect(!TerminalBotMentionShortcut.matches(
            modifiers: [.command],
            charactersIgnoringModifiers: "2",
            keyCode: TerminalBotMentionShortcut.ansiTwoKeyCode
        ))
        // Ctrl+@ is terminal NUL / Emacs mark.
        #expect(!TerminalBotMentionShortcut.matches(
            modifiers: [.control, .shift],
            charactersIgnoringModifiers: "@",
            keyCode: TerminalBotMentionShortcut.ansiTwoKeyCode
        ))
        // Option+@ is used for typing '@' on European layouts.
        #expect(!TerminalBotMentionShortcut.matches(
            modifiers: [.option],
            charactersIgnoringModifiers: "@",
            keyCode: TerminalBotMentionShortcut.ansiTwoKeyCode
        ))
        // Extra modifiers should not match.
        #expect(!TerminalBotMentionShortcut.matches(
            modifiers: [.command, .shift, .option],
            charactersIgnoringModifiers: "@",
            keyCode: TerminalBotMentionShortcut.ansiTwoKeyCode
        ))
    }

    @Test
    func onboardingHintTriggersOnlyOnStandaloneAtAndRespectsCooldown() {
        var tracker = TerminalAtMentionTracker()

        // Start of input -> standalone '@' shows hint.
        let first = tracker.noteCommittedText("@", now: 100, canShowOnboardingHint: true)
        #expect(first == .showHint)
        #expect(tracker.hasPendingStandaloneAt)

        // Typing a letter after '@' clears pending standalone '@' without aggressively hiding the tip.
        let typed = tracker.noteCommittedText("c", now: 101, canShowOnboardingHint: true)
        #expect(typed == .none)
        #expect(!tracker.hasPendingStandaloneAt)

        // Typing '@' inside a word (e.g. email or ssh user@host) never triggers the hint.
        let emailAt = tracker.noteCommittedText("@", now: 200, canShowOnboardingHint: true)
        #expect(emailAt == .none)
        #expect(!tracker.hasPendingStandaloneAt)

        // Whitespace restores word boundary; within 30s cooldown, hint does not re-appear.
        #expect(tracker.noteCommittedText(" ", now: 110, canShowOnboardingHint: true) == .none)
        let cooled = tracker.noteCommittedText("@", now: 115, canShowOnboardingHint: true)
        #expect(cooled == .none)
        #expect(tracker.hasPendingStandaloneAt)

        // After 30s cooldown expires, a fresh standalone '@' shows the hint again.
        #expect(tracker.noteControlKey(.enter) == .dismissHint)
        let afterCooldown = tracker.noteCommittedText("@", now: 145, canShowOnboardingHint: true)
        #expect(afterCooldown == .showHint)
        #expect(tracker.hasPendingStandaloneAt)
    }

    @Test
    func controlKeysAndDoubleAtDismissHintAndClearPendingAt() {
        var tracker = TerminalAtMentionTracker()

        #expect(tracker.noteCommittedText("@", now: 10, canShowOnboardingHint: true) == .showHint)
        #expect(tracker.hasPendingStandaloneAt)

        // Backspace immediately after standalone '@' deletes it and hides the hint.
        #expect(tracker.noteControlKey(.backspace) == .dismissHint)
        #expect(!tracker.hasPendingStandaloneAt)

        // Double '@@' clears pending standalone '@' and dismisses the hint.
        #expect(tracker.noteCommittedText("@", now: 50, canShowOnboardingHint: true) == .showHint)
        #expect(tracker.noteCommittedText("@", now: 50.1, canShowOnboardingHint: true) == .dismissHint)
        #expect(!tracker.hasPendingStandaloneAt)

        // Escape and focus loss reset cleanly.
        #expect(tracker.noteControlKey(.escape) == .dismissHint)
        #expect(tracker.noteCommittedText("@", now: 90, canShowOnboardingHint: true) == .showHint)
        #expect(tracker.resetForFocusChange() == .dismissHint)
        #expect(!tracker.hasPendingStandaloneAt)
    }

    @Test
    func tracksPendingStandaloneAtEvenAfterOnboardingIsDismissed() {
        var tracker = TerminalAtMentionTracker()

        // Even when onboarding hint is permanently dismissed, tracker still tracks
        // standalone '@' so pressing Cmd+@ right after typing '@' replaces it cleanly.
        let action = tracker.noteCommittedText("@", now: 10, canShowOnboardingHint: false)
        #expect(action == .none)
        #expect(tracker.hasPendingStandaloneAt)

        tracker.noteInsertedBotMention()
        #expect(!tracker.hasPendingStandaloneAt)
    }

    @Test
    func preferencesPersistPermanentDismissalOnShortcutUseOrManualDismiss() {
        let suiteName = "TerminalBotMentionPickerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(!TerminalBotMentionHintPreferences.isPermanentlyDismissed(defaults: defaults))

        TerminalBotMentionHintPreferences.markUsedShortcut(defaults: defaults)
        #expect(TerminalBotMentionHintPreferences.isPermanentlyDismissed(defaults: defaults))

        TerminalBotMentionHintPreferences.reset(defaults: defaults)
        #expect(!TerminalBotMentionHintPreferences.isPermanentlyDismissed(defaults: defaults))

        TerminalBotMentionHintPreferences.dismissPermanently(defaults: defaults)
        #expect(TerminalBotMentionHintPreferences.isPermanentlyDismissed(defaults: defaults))
    }

    @Test
    func mentionInsertionTextFormatsHandlesConsistentlyWithVisualComposer() {
        let simple = AgentComposerBotMention(id: "coder", handle: "coder", title: "Coder")
        let spaced = AgentComposerBotMention(id: "code-rev", handle: "Code Reviewer", title: "Code Reviewer")

        #expect(TerminalAtMentionTracker.mentionInsertionText(for: simple) == "@coder ")
        #expect(TerminalAtMentionTracker.mentionInsertionText(for: spaced) == "@\"Code Reviewer\" ")
    }

    @Test
    func popoverPlacementAnchorsAboveCursorNearBottomAndBelowNearTopWithClamping() {
        let container = CGSize(width: 600, height: 400)
        let popSize = TerminalBotMentionPopoverPlacement.size(forBotCount: 3, containerSize: container)
        #expect(popSize.width == TerminalBotMentionPopoverPlacement.preferredWidth)

        // Cursor near bottom (e.g. CLI prompt): popover opens above cursor.
        let bottomCursor = CGRect(x: 120, y: 340, width: 9, height: 18)
        let aboveOrigin = TerminalBotMentionPopoverPlacement.origin(
            cursorRect: bottomCursor,
            popoverSize: popSize,
            containerSize: container
        )
        #expect(aboveOrigin.x == 120)
        #expect(aboveOrigin.y + popSize.height <= bottomCursor.minY)

        // Cursor near top: popover opens below cursor.
        let topCursor = CGRect(x: 40, y: 20, width: 9, height: 18)
        let belowOrigin = TerminalBotMentionPopoverPlacement.origin(
            cursorRect: topCursor,
            popoverSize: popSize,
            containerSize: container
        )
        #expect(belowOrigin.x == 40)
        #expect(belowOrigin.y >= topCursor.maxY)

        // Cursor near right edge: popover clamps horizontally inside pane bounds.
        let rightEdgeCursor = CGRect(x: 560, y: 340, width: 9, height: 18)
        let clampedOrigin = TerminalBotMentionPopoverPlacement.origin(
            cursorRect: rightEdgeCursor,
            popoverSize: popSize,
            containerSize: container
        )
        #expect(clampedOrigin.x + popSize.width <= container.width - TerminalBotMentionPopoverPlacement.edgeMargin + 0.01)
    }
}
