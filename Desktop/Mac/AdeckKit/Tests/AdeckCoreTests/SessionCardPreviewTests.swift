import XCTest
@testable import AdeckCore
@testable import AdeckHUD

final class SessionCardPreviewTests: XCTestCase {
    func testCompletedCardPrefersAnswerOverPrompt() {
        var session = SessionSnapshot()
        session.lastUserPrompt = "Why does the simulator default to iPhone Duo?"
        session.lastAssistantMessage = "  The script hardcodes the simulator name.\n"

        let preview = SessionCardPreview(session: session)

        XCTAssertEqual(preview.text, "The script hardcodes the simulator name.")
        XCTAssertEqual(preview.userPrompt, "Why does the simulator default to iPhone Duo?")
        XCTAssertTrue(preview.isAnswer)
    }

    func testPromptCaptionIsSingleLineWithoutChangingStoredPrompt() {
        var session = SessionSnapshot()
        let prompt = "  First line\n\tsecond   line  "
        session.lastUserPrompt = prompt
        session.lastAssistantMessage = "Answer"

        let preview = SessionCardPreview(session: session)

        XCTAssertEqual(preview.userPrompt, "First line second line")
        XCTAssertEqual(preview.text, "Answer")
        XCTAssertEqual(session.lastUserPrompt, prompt)
    }

    func testPromptCaptionIsOmittedForMissingOrBlankPrompts() {
        for prompt in [nil, "", " \n\t "] as [String?] {
            var session = SessionSnapshot()
            session.lastUserPrompt = prompt
            session.lastAssistantMessage = "Answer"

            let preview = SessionCardPreview(session: session)

            XCTAssertNil(preview.userPrompt)
            XCTAssertEqual(preview.text, "Answer")
        }
    }

    func testPromptCaptionHasBothBaselineTranslations() throws {
        let english = try XCTUnwrap(L10n.strings["en"]?["session_user_prompt"])
        let chinese = try XCTUnwrap(L10n.strings["zh"]?["session_user_prompt"])
        XCTAssertEqual(String(format: english, "Rate is 100%"), "You: Rate is 100%")
        XCTAssertEqual(String(format: chinese, "Rate is 100%"), "你：Rate is 100%")
    }

    func testCompletedCardFallsBackToPromptWithoutAnswer() {
        var session = SessionSnapshot()
        session.lastUserPrompt = "Explain the script"
        for answer in [nil, "", " \n "] as [String?] {
            session.lastAssistantMessage = answer
            let preview = SessionCardPreview(session: session)
            XCTAssertEqual(preview.text, "Explain the script")
            XCTAssertFalse(preview.isAnswer)
        }
    }

    func testActiveCardKeepsCurrentPromptInsteadOfPreviousAnswer() {
        var session = SessionSnapshot()
        session.lastUserPrompt = "Run the next task"
        session.lastAssistantMessage = "Previous task result"
        for status in [AgentStatus.processing, .running, .waitingApproval, .waitingQuestion] {
            session.status = status
            let preview = SessionCardPreview(session: session)
            XCTAssertEqual(preview.text, "Run the next task")
            XCTAssertEqual(preview.userPrompt, "Run the next task")
            XCTAssertFalse(preview.isAnswer)
        }
    }

    func testExpandedAnswerKeepsFullTextForScrolling() {
        var session = SessionSnapshot()
        let answer = (1...20).map { "Answer line \($0)" }.joined(separator: "\n")
        session.lastAssistantMessage = answer
        let preview = SessionCardPreview(session: session)

        XCTAssertEqual(preview.text, answer)
        XCTAssertEqual(preview.lineLimit(isFirstCompletionPresentation: true), 7)
        XCTAssertEqual(preview.lineLimit(isFirstCompletionPresentation: false), 1)
    }

    func testPromptNeverUsesExpandedAnswerViewport() {
        var session = SessionSnapshot()
        session.lastUserPrompt = "User prompt"
        XCTAssertEqual(SessionCardPreview(session: session).lineLimit(isFirstCompletionPresentation: true), 1)
    }

    func testCursorWrappedPromptIsStrippedInCardPreview() {
        var session = SessionSnapshot()
        session.status = .processing
        session.lastUserPrompt = """
        <timestamp>Monday, Nov 23, 2026, 11:31 AM (UTC+8)</timestamp>
        <user_query>
        修复 Cursor 展示的文案
        </user_query>
        """

        let preview = SessionCardPreview(session: session)

        XCTAssertEqual(preview.userPrompt, "修复 Cursor 展示的文案")
        XCTAssertEqual(preview.text, "修复 Cursor 展示的文案")
        XCTAssertFalse(preview.isAnswer)
    }

    func testOnlyFirstPresentationOfEachCompletedTurnExpands() {
        var history = CompletionPreviewHistory()
        let firstTurn = Date(timeIntervalSince1970: 100)
        let secondTurn = Date(timeIntervalSince1970: 200)

        XCTAssertFalse(history.begin(sessionID: "session", turnEndedAt: nil))
        XCTAssertTrue(history.begin(sessionID: "session", turnEndedAt: firstTurn))
        XCTAssertFalse(history.begin(sessionID: "session", turnEndedAt: firstTurn))
        XCTAssertTrue(history.begin(sessionID: "session", turnEndedAt: secondTurn))
        XCTAssertFalse(history.begin(sessionID: "session", turnEndedAt: secondTurn))
        XCTAssertTrue(history.begin(sessionID: "other-session", turnEndedAt: secondTurn))
    }

    func testPanelReservesSpaceForPromptCaptions() {
        XCTAssertEqual(
            AgentPanelMetrics.maximumHeight(maxVisibleSessions: 3, fontSize: 13, screenHeight: 1000),
            519
        )
    }

    func testPanelAllowsExpandedReplyAndStaysWithinScreen() {
        let compactBudget = CGFloat(2 * 90 + 60)
        let height = AgentPanelMetrics.maximumHeight(maxVisibleSessions: 2, fontSize: 13, screenHeight: 900)
        XCTAssertGreaterThan(height, compactBudget)
        XCTAssertLessThanOrEqual(height, 900 - 24)
        XCTAssertEqual(
            AgentPanelMetrics.maximumHeight(maxVisibleSessions: 10, fontSize: 24, screenHeight: 400),
            400 - 24
        )
    }

    func testRenderedTextUsesUnifiedInlineMarkdownForAnswers() {
        let source = "(`性能优化` 会话还在改 `GlobalResourceMonitor.swift`，90 秒后再检查并继续构建。)"
        let rendered = SessionCardPreview.renderedText(source, useMarkdown: true)

        XCTAssertEqual(
            String(rendered.characters),
            "(性能优化 会话还在改 GlobalResourceMonitor.swift，90 秒后再检查并继续构建。)"
        )
        XCTAssertEqual(rendered, ChatMessageTextFormatter.inlineMarkdown(source))
    }

    func testRenderedTextHandlesFencedCodeBlocksAndLiteralMode() {
        let fenced = "Updated `origin/main`:\n```swift\nlet value = 1\n```"
        let markdownRendered = SessionCardPreview.renderedText(fenced, useMarkdown: true)
        XCTAssertEqual(String(markdownRendered.characters), "Updated origin/main:\nlet value = 1")

        let literalPrompt = "Use `origin/main` and **bold** literally"
        let literalRendered = SessionCardPreview.renderedText(literalPrompt, useMarkdown: false)
        XCTAssertEqual(String(literalRendered.characters), literalPrompt)
    }
}
