import Foundation
import Testing
@testable import Adeck

@Suite
struct TerminalWindowTitleFormatterTests {
    @Test func combinesShortDirectoryWithTheFullTabName() {
        #expect(TerminalWindowTitleFormatter.format(
            workingDirectory: "/Users/test/Projects/Works/sample-workspace",
            tabTitle: "*fix-nle-source-ssue")
            == ".../Projects/Works/sample-workspace -> *fix-nle-source-ssue")
    }

    @Test func preservesMeaningfulAgentStatusPrefixes() {
        for title in ["*fix-source", "✳ fix-source", "⏺ fix-source"] {
            #expect(TerminalWindowTitleFormatter.format(
                workingDirectory: "/tmp/project", tabTitle: title) == "/tmp/project -> \(title)")
        }
    }

    @Test func directoryOnlyTitlesAreNotRepeated() {
        let directory = "/Users/test/Projects/Works/sample-workspace"
        for title in [directory, ".../Projects/Works/sample-workspace", "…/Projects/Works/sample-workspace", "sample-workspace"] {
            #expect(TerminalWindowTitleFormatter.format(workingDirectory: directory, tabTitle: title)
                == ".../Projects/Works/sample-workspace")
        }
    }

    @Test func comparisonCanIgnoreDecorationWithoutChangingTheDisplayedName() {
        #expect(TerminalWindowTitleFormatter.format(
            workingDirectory: "/tmp/project", tabTitle: "✳ fix-source", comparisonTitle: "fix-source")
            == "/tmp/project -> ✳ fix-source")
    }

    @Test func missingDirectoryAndEmptyTitlesAreHandled() {
        #expect(TerminalWindowTitleFormatter.format(workingDirectory: nil, tabTitle: "Task") == "Task")
        #expect(TerminalWindowTitleFormatter.format(workingDirectory: " \n", tabTitle: "Task") == "Task")
        #expect(TerminalWindowTitleFormatter.format(workingDirectory: "/tmp/project", tabTitle: " \n") == "/tmp/project")
    }

    @Test func shortAndRootPathsRemainReadable() {
        #expect(TerminalWindowTitleFormatter.shortenedPath("/") == "/")
        #expect(TerminalWindowTitleFormatter.shortenedPath("/tmp/project") == "/tmp/project")
        #expect(TerminalWindowTitleFormatter.shortenedPath("~/Projects/Works/sample-workspace")
            == ".../Projects/Works/sample-workspace")
    }

    @Test func changingDirectoryOrTabNameChangesOnlyThePresentation() {
        let name = "Task"
        #expect(TerminalWindowTitleFormatter.format(workingDirectory: "/tmp/first", tabTitle: name) == "/tmp/first -> Task")
        #expect(TerminalWindowTitleFormatter.format(workingDirectory: "/tmp/second", tabTitle: name) == "/tmp/second -> Task")
        #expect(TerminalWindowTitleFormatter.format(workingDirectory: "/tmp/second", tabTitle: "Renamed") == "/tmp/second -> Renamed")
        #expect(name == "Task")
    }

    @Test func activeUserPromptReplacesGenericTabTitleAndPreservesStatusGlyph() {
        #expect(TerminalWindowTitleFormatter.format(
            workingDirectory: "/Users/test/Projects/Personal/agentic-tty",
            tabTitle: "codex",
            userPrompt: "Fix the build\n  and add tests")
            == ".../Projects/Personal/agentic-tty -> Fix the build and add tests")

        #expect(TerminalWindowTitleFormatter.format(
            workingDirectory: "/tmp/project",
            tabTitle: "⠂ Claude Code",
            userPrompt: "Refactor auth middleware")
            == "/tmp/project -> ⠂ Refactor auth middleware")

        #expect(TerminalWindowTitleFormatter.format(
            workingDirectory: "/tmp/project",
            tabTitle: "Backend",
            userPrompt: "Add rate limiting",
            titleOverride: "Backend")
            == "/tmp/project -> Backend · Add rate limiting")
    }

    @Test func blankPromptFallsBackToNormalFormattingAndLongPromptsTruncate() {
        #expect(TerminalWindowTitleFormatter.format(
            workingDirectory: "/tmp/project",
            tabTitle: "Task",
            userPrompt: "   \n\t  ")
            == "/tmp/project -> Task")

        let longPrompt = String(repeating: "a", count: TerminalWindowTitleFormatter.maxPromptLength + 25)
        let normalized = TerminalWindowTitleFormatter.normalizePrompt(longPrompt)
        #expect(normalized?.count == TerminalWindowTitleFormatter.maxPromptLength)
        #expect(normalized?.hasSuffix("…") == true)
    }

    @Test func topTabTitleFormattingPreservesBellAndOverride() {
        #expect(TerminalWindowTitleFormatter.formatTopTabTitle(
            windowTitle: "codex",
            userPrompt: nil) == nil)
        #expect(TerminalWindowTitleFormatter.formatTopTabTitle(
            windowTitle: "🔔 ✳ Claude Code",
            userPrompt: "Check CI failures")
            == "🔔 ✳ Check CI failures")
        #expect(TerminalWindowTitleFormatter.formatTopTabTitle(
            windowTitle: "API",
            userPrompt: "Add health check",
            titleOverride: "API")
            == "API · Add health check")
    }

    @Test func renamedAgentSessionUpdatesTopBarAndTopTabTitle() {
        // Explicit `/rename` after last prompt immediately replaces the stale prompt.
        #expect(TerminalWindowTitleFormatter.format(
            workingDirectory: "/Users/me/Projects/Personal/aihub",
            tabTitle: "✳ casual-aihub-greetings",
            userPrompt: "你在做啥啊",
            renamedTitle: "casual-aihub-greetings",
            renameSupersedesPrompt: true)
            == ".../Projects/Personal/aihub -> ✳ casual-aihub-greetings")

        #expect(TerminalWindowTitleFormatter.formatTopTabTitle(
            windowTitle: "🔔 ✳ casual-aihub-greetings",
            userPrompt: "你在做啥啊",
            renamedTitle: "casual-aihub-greetings",
            renameSupersedesPrompt: true)
            == "🔔 ✳ casual-aihub-greetings")

        // A new prompt submitted after `/rename` shows both renamed title and prompt.
        #expect(TerminalWindowTitleFormatter.format(
            workingDirectory: "/Users/me/Projects/Personal/aihub",
            tabTitle: "✳ casual-aihub-greetings",
            userPrompt: "修复登录 bug",
            renamedTitle: "casual-aihub-greetings",
            renameSupersedesPrompt: false)
            == ".../Projects/Personal/aihub -> ✳ casual-aihub-greetings · 修复登录 bug")
    }

    @Test func cursorTrailingStatusHoistsIntoTopTabAndPromptTitles() {
        #expect(TerminalWindowTitleFormatter.formatTopTabTitle(
            windowTitle: "New Message Summary - ⏳ Working ..·",
            userPrompt: nil)
            == "◑ New Message Summary")

        #expect(TerminalWindowTitleFormatter.formatTopTabTitle(
            windowTitle: "🔔 New Message Summary - 🔐 Waiting for confirmation",
            userPrompt: nil)
            == "🔔 ● New Message Summary")

        #expect(TerminalWindowTitleFormatter.formatTopTabTitle(
            windowTitle: "Hello There - ✅ Ready",
            userPrompt: nil)
            == "Hello There")

        #expect(TerminalWindowTitleFormatter.formatTopTabTitle(
            windowTitle: "🔔 New Message Summary - ⌨️ Running shell command",
            userPrompt: "Run unit tests")
            == "🔔 ◐ Run unit tests")

        #expect(TerminalWindowTitleFormatter.format(
            workingDirectory: "/tmp/project",
            tabTitle: "◐ New Message Summary",
            userPrompt: "Run unit tests")
            == "/tmp/project -> ◐ Run unit tests")
    }

    @Test func synthesizedExecutionStatusFormatsAgyTitlesWithoutDuplicatingNativeGlyphs() {
        #expect(TerminalWindowTitleFormatter.format(
            workingDirectory: "/Users/test/Projects/Personal/agentic-tty",
            tabTitle: "agy --dangerously-skip-permissions",
            userPrompt: "Add execution status",
            renamedTitle: "Agy Status",
            renameSupersedesPrompt: true,
            agentExecutionStatus: .working,
            statusFrameIndex: 2)
            == ".../Projects/Personal/agentic-tty -> ◑ Agy Status")

        #expect(TerminalWindowTitleFormatter.formatTopTabTitle(
            windowTitle: "agy --dangerously-skip-permissions",
            userPrompt: nil,
            renamedTitle: "Agy Status",
            renameSupersedesPrompt: true,
            agentExecutionStatus: .waiting)
            == "● Agy Status")

        #expect(TerminalWindowTitleFormatter.formatTopTabTitle(
            windowTitle: "🔔 agy",
            userPrompt: nil,
            agentExecutionStatus: .working,
            statusFrameIndex: 3)
            == "🔔 ◒ agy")

        #expect(TerminalWindowTitleFormatter.format(
            workingDirectory: "/tmp/project",
            tabTitle: "project",
            agentExecutionStatus: .working,
            statusFrameIndex: 1)
            == "◓ /tmp/project")

        // Native status glyphs (Claude/Codex/Cursor) always take precedence.
        #expect(TerminalWindowTitleFormatter.format(
            workingDirectory: "/tmp/project",
            tabTitle: "⠂ Claude Code",
            userPrompt: "Refactor auth",
            agentExecutionStatus: .working,
            statusFrameIndex: 2)
            == "/tmp/project -> ⠂ Refactor auth")

        #expect(TerminalWindowTitleFormatter.formatTopTabTitle(
            windowTitle: "New Message Summary - ⏳ Working ..·",
            userPrompt: nil,
            agentExecutionStatus: .working,
            statusFrameIndex: 0)
            == "◑ New Message Summary")

        // Cursor CLI's explicit Ready suffix must never get a synthesized working spinner.
        #expect(TerminalWindowTitleFormatter.formatTopTabTitle(
            windowTitle: "Resolve Live Replay Conflicts - ✅ Ready",
            userPrompt: nil,
            agentExecutionStatus: .working,
            statusFrameIndex: 2)
            == "Resolve Live Replay Conflicts")

        #expect(TerminalWindowTitleFormatter.formatTopTabTitle(
            windowTitle: "Resolve Live Replay Conflicts - ✅ Ready",
            userPrompt: "Continue fixing conflicts",
            agentExecutionStatus: .working,
            statusFrameIndex: 2)
            == "Continue fixing conflicts")

        #expect(TerminalWindowTitleFormatter.format(
            workingDirectory: "/tmp/project",
            tabTitle: "Resolve Live Replay Conflicts - ✅ Ready",
            userPrompt: "Continue fixing conflicts",
            agentExecutionStatus: .working,
            statusFrameIndex: 2)
            == "/tmp/project -> Continue fixing conflicts")

        // Idle sessions emit no synthesized prefix.
        #expect(TerminalWindowTitleFormatter.formatTopTabTitle(
            windowTitle: "agy",
            userPrompt: nil,
            agentExecutionStatus: nil)
            == nil)
    }
}
