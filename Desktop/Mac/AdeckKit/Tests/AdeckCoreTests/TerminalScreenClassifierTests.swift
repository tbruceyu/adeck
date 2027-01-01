import XCTest
import AdeckCore

final class TerminalScreenClassifierTests: XCTestCase {
    /// The exact screen from a Cursor Agent launch that swallowed the task:
    /// `agent --yolo` in an untrusted directory.
    func testCursorWorkspaceTrustIsAnsweredWithTheTrustKey() {
        let screen = """
        ⚠ Workspace Trust Required

        Cursor Agent can execute code and access files in this directory.

        Do you trust the contents of this directory?

          /Users/example/Projects/my_dramas

        ▶ [a] Trust this workspace
          [q] Quit

        Use arrow keys to navigate, Enter to select, or press the key shown
        """
        XCTAssertEqual(
            TerminalScreenClassifier.assess(screenText: screen),
            .autoAnswerablePrompt(ruleID: "cursor-workspace-trust", keystrokes: "a")
        )
    }

    /// Captured from Claude Code 2.1.322 in a fresh workspace: the selection
    /// starts on "No, exit", so Enter would quit. The gate must first move
    /// the selection, then confirm only once the affirmative is selected.
    func testClaudeTrustWithNoExitSelectedMovesDownFirst() {
        let screen = """
        Accessing workspace:
        /private/tmp/fresh-ws2-claude
        Quick safety check: Is this a project you created or one you trust? (Like your
        own code, a well-known open source project, or work from your team). If not,
        take a moment to review what's in this folder first.
        Claude Code'll be able to read, edit, and execute files here.
        Security guide
        ❯ No, exit
          Yes, I trust this folder
        Enter to confirm · Esc to cancel
        """
        XCTAssertEqual(
            TerminalScreenClassifier.assess(screenText: screen),
            .autoAnswerablePrompt(ruleID: "claude-trust-select", keystrokes: "\u{1B}[B")
        )
    }

    func testClaudeTrustWithAffirmativeSelectedConfirmsWithEnter() {
        let screen = """
        Quick safety check: Is this a project you created or one you trust?
        Claude Code'll be able to read, edit, and execute files here.
          No, exit
        ❯ Yes, I trust this folder
        Enter to confirm · Esc to cancel
        """
        XCTAssertEqual(
            TerminalScreenClassifier.assess(screenText: screen),
            .autoAnswerablePrompt(ruleID: "claude-trust-confirm", keystrokes: "\r")
        )
    }

    /// Codex and TraeCli share this menu. With the affirmative visibly
    /// selected, Enter confirms it.
    func testCodexAndTraeTrustWithAffirmativeSelectedConfirmsWithEnter() {
        let screen = """
        > You are in /private/tmp/fresh-ws2-codex

        Do you trust the contents of this directory? Working with untrusted
        contents comes with higher risk of prompt injection. Trusting the
        directory allows project-local config, hooks, and exec policies to load.

        › 1. Yes, continue
          2. No, quit

        Press enter to continue
        """
        XCTAssertEqual(
            TerminalScreenClassifier.assess(screenText: screen),
            .autoAnswerablePrompt(ruleID: "codex-trust-confirm", keystrokes: "\r")
        )
    }

    func testCodexAndTraeTrustWithQuitSelectedMovesDownFirst() {
        let screen = """
        Do you trust the contents of this directory?

          1. Yes, continue
        › 2. No, quit

        Press enter to continue
        """
        XCTAssertEqual(
            TerminalScreenClassifier.assess(screenText: screen),
            .autoAnswerablePrompt(ruleID: "codex-trust-select", keystrokes: "\u{1B}[B")
        )
    }

    /// Launch policy: every selectable prompt is auto-answered
    /// affirmatively. Folder access starts unselected here, so the gate
    /// moves the selection first; the next read confirms before Enter.
    func testTraeFolderAccessIsAutoAnswered() {
        XCTAssertEqual(
            TerminalScreenClassifier.assess(screenText: """
                Folder access
                Trae wants to access /Users/example/other
                  Continue and create sandbox
                  Quit
                """),
            .autoAnswerablePrompt(ruleID: "trae-folder-access-select", keystrokes: "\u{1B}[B")
        )
        XCTAssertEqual(
            TerminalScreenClassifier.assess(screenText: """
                Folder access
                › Continue and create sandbox
                  Quit
                """),
            .autoAnswerablePrompt(ruleID: "trae-folder-access-confirm", keystrokes: "\r")
        )
    }

    func testHooksReviewIsAutoAnswered() {
        XCTAssertEqual(
            TerminalScreenClassifier.assess(screenText: """
                Hooks need review
                  Trust all and continue
                  Continue without trusting (hooks won't run)
                """),
            .autoAnswerablePrompt(ruleID: "hooks-review-select", keystrokes: "\u{1B}[B")
        )
        XCTAssertEqual(
            TerminalScreenClassifier.assess(screenText: """
                Hooks need review
                › Trust all and continue
                  Continue without trusting (hooks won't run)
                """),
            .autoAnswerablePrompt(ruleID: "hooks-review-confirm", keystrokes: "\r")
        )
    }

    func testPermissionMenuIsAutoAnswered() {
        XCTAssertEqual(
            TerminalScreenClassifier.assess(screenText: """
                Do you want to proceed with this command?
                  1. Yes
                  2. No
                """),
            .autoAnswerablePrompt(ruleID: "permission-select", keystrokes: "\u{1B}[B")
        )
        XCTAssertEqual(
            TerminalScreenClassifier.assess(screenText: """
                Do you want to proceed with this command?
                ❯ 1. Yes
                  2. No
                """),
            .autoAnswerablePrompt(ruleID: "permission-confirm", keystrokes: "\r")
        )
    }

    func testClaudeFirstRunThemePickerAcceptsTheDefault() {
        let screen = """
        Welcome to Claude Code
        Let's get started.
        Choose the text style that looks best with your terminal
        ❯ Dark mode
          Light mode
        """
        XCTAssertEqual(
            TerminalScreenClassifier.assess(screenText: screen),
            .autoAnswerablePrompt(ruleID: "claude-theme-picker", keystrokes: "\r")
        )
    }

    func testLoginPromptIsNeverAutoAnswered() {
        let assessment = TerminalScreenClassifier.assess(
            screenText: "You are not logged in. Please sign in to continue."
        )
        XCTAssertEqual(assessment, .blockedPrompt(ruleID: "login-required"))
        XCTAssertTrue(assessment.isPrompt)
    }

    /// Credential entry is the one screen no keystroke can answer: without
    /// a secret to type, auto-answering is impossible (and the task text
    /// must never land in a credential field).
    func testCredentialEntryCannotBeAutoAnswered() {
        let assessment = TerminalScreenClassifier.assess(
            screenText: "Enter your API key:"
        )
        XCTAssertEqual(assessment, .blockedPrompt(ruleID: "login-required"))
    }

    func testBlockedRulesWinOverTrustOnTheSameScreen() {
        // A screen mentioning both trust and a login requirement must not
        // receive any keystroke.
        let assessment = TerminalScreenClassifier.assess(
            screenText: "[a] Trust this workspace\nYou are not logged in."
        )
        XCTAssertEqual(assessment, .blockedPrompt(ruleID: "login-required"))
    }

    func testOrdinaryUnauthorizedWordInCodeDoesNotFalsePositiveAsLoginRequired() {
        // Code snippets or git diffs mentioning "unauthorized" must not trip login-required.
        let codeScreen = """
        ❯ Fix the unauthorized_user check in AuthMiddleware.swift
        ? for shortcuts
        """
        XCTAssertEqual(TerminalScreenClassifier.assess(screenText: codeScreen), .readyInput)

        // Explicit HTTP 401 unauthorized still trips login-required.
        XCTAssertEqual(
            TerminalScreenClassifier.assess(screenText: "Request failed: 401 Unauthorized"),
            .blockedPrompt(ruleID: "login-required")
        )
    }

    func testComposerAndWorkingAndEmptyScreens() {
        XCTAssertEqual(TerminalScreenClassifier.assess(screenText: "  \n\n"), .empty)
        XCTAssertEqual(
            TerminalScreenClassifier.assess(screenText: "❯ \n? for shortcuts"),
            .readyInput
        )
        XCTAssertEqual(
            TerminalScreenClassifier.assess(screenText: "⠋ Loading…"),
            .working
        )
        XCTAssertEqual(
            TerminalScreenClassifier.assess(screenText: "just some banner text"),
            .unknown
        )
    }

    func testNormalizationIgnoresPaddingBlankRows() {
        let a = TerminalScreenClassifier.stabilityHash("hello\n\n\n   \n")
        let b = TerminalScreenClassifier.stabilityHash("hello")
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(
            TerminalScreenClassifier.stabilityHash("hello"),
            TerminalScreenClassifier.stabilityHash("hello world")
        )
    }

    func testStabilityTrackerRequiresTheFullInterval() {
        var tracker = TerminalStabilityTracker()
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(tracker.observe(hash: 7, at: start))
        XCTAssertFalse(tracker.observe(hash: 7, at: start.addingTimeInterval(0.5)))
        XCTAssertFalse(tracker.isStable(for: 0.75, at: start.addingTimeInterval(0.5)))
        XCTAssertTrue(tracker.isStable(for: 0.75, at: start.addingTimeInterval(0.75)))
        // Any change restarts the clock.
        XCTAssertTrue(tracker.observe(hash: 8, at: start.addingTimeInterval(0.8)))
        XCTAssertFalse(tracker.isStable(for: 0.75, at: start.addingTimeInterval(1.0)))
        tracker.reset()
        XCTAssertFalse(tracker.isStable(for: 0, at: start))
    }
}
