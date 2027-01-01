import Foundation
import XCTest
@testable import AdeckCore
@testable import AdeckHUD

final class JSONLTailerTests: XCTestCase {
    private final class DeltaCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [ConversationTailDelta] = []
        private var waiters: [(predicate: (ConversationTailDelta) -> Bool, expectation: XCTestExpectation)] = []

        func append(_ delta: ConversationTailDelta) {
            lock.lock()
            items.append(delta)
            var remaining: [(predicate: (ConversationTailDelta) -> Bool, expectation: XCTestExpectation)] = []
            var fulfilled: [XCTestExpectation] = []
            for waiter in waiters {
                if waiter.predicate(delta) {
                    fulfilled.append(waiter.expectation)
                } else {
                    remaining.append(waiter)
                }
            }
            waiters = remaining
            lock.unlock()

            for exp in fulfilled {
                exp.fulfill()
            }
        }

        func expect(
            _ expectation: XCTestExpectation,
            matching predicate: @escaping (ConversationTailDelta) -> Bool
        ) {
            lock.lock()
            let alreadyMatched = items.contains(where: predicate)
            if !alreadyMatched {
                waiters.append((predicate, expectation))
            }
            lock.unlock()

            if alreadyMatched {
                expectation.fulfill()
            }
        }

        var snapshot: [ConversationTailDelta] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }
    }

    private func makeTempFile(initialContents: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("jsonl-tailer-\(UUID().uuidString)")
            .appendingPathExtension("jsonl")
        try initialContents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func append(_ string: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(string.utf8))
    }

    func testPartialLineAcrossMultipleWritesDoesNotDuplicateOrRewind() throws {
        let initialLine = #"{"type":"user","message":{"role":"user","content":"before-attach"}}"# + "\n"
        let url = try makeTempFile(initialContents: initialLine)
        defer { try? FileManager.default.removeItem(at: url) }

        let collector = DeltaCollector()
        let queue = DispatchQueue(label: "test.jsonl-tailer.partial")
        let tailer = JSONLTailer(queue: queue) { delta in
            collector.append(delta)
        }
        defer { tailer.detachAll() }

        tailer.attach(sessionId: "s1", filePath: url.path)
        // Ensure attach completes on the tailer queue before writing.
        queue.sync {}

        // Split one JSONL line across many small writes so DispatchSource fires
        // repeatedly before the terminating newline arrives.
        let fullLine = #"{"type":"assistant","message":{"role":"assistant","content":"chunked-reply-0123456789"}}"# + "\n"
        let bytes = Array(fullLine.utf8)
        let step = 7
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + step, bytes.count)
            let chunk = String(decoding: bytes[offset..<end], as: UTF8.self)
            try append(chunk, to: url)
            offset = end
            // Let the tailer queue observe intermediate partial writes.
            queue.sync {}
            Thread.sleep(forTimeInterval: 0.005)
        }

        let firstExp = expectation(description: "first chunked line emitted")
        collector.expect(firstExp) { $0.lastAssistantMessage == "chunked-reply-0123456789" }
        wait(for: [firstExp], timeout: 2.0)

        // Write a second complete line. Previously, the offset overshoot after
        // a partial line caused `st_size < watch.offset` to trigger a false
        // truncation rewind to 0 and re-emit "before-attach".
        let secondLine = #"{"type":"assistant","message":{"role":"assistant","content":"second-reply"}}"# + "\n"
        try append(secondLine, to: url)

        let secondExp = expectation(description: "second line emitted")
        collector.expect(secondExp) { $0.lastAssistantMessage == "second-reply" }
        wait(for: [secondExp], timeout: 2.0)

        let deltas = collector.snapshot
        XCTAssertFalse(
            deltas.contains(where: { $0.lastUserPrompt == "before-attach" }),
            "Partial-line offset tracking must not rewind past the attach offset"
        )
    }

    func testOversizedLineIsDiscardedAndSubsequentLinesResume() throws {
        let url = try makeTempFile(initialContents: "")
        defer { try? FileManager.default.removeItem(at: url) }

        let collector = DeltaCollector()
        let queue = DispatchQueue(label: "test.jsonl-tailer.oversized")
        let tailer = JSONLTailer(queue: queue, maxLineBytes: 256) { delta in
            collector.append(delta)
        }
        defer { tailer.detachAll() }

        tailer.attach(sessionId: "s1", filePath: url.path)
        queue.sync {}

        // Emit a 2 KB single JSONL line in multiple chunks exceeding maxLineBytes.
        let oversizedPrefix = #"{"type":"assistant","message":{"role":"assistant","content":""#
        try append(oversizedPrefix, to: url)
        queue.sync {}
        for _ in 0..<10 {
            try append(String(repeating: "x", count: 200), to: url)
            queue.sync {}
        }
        try append(#""}}"# + "\n", to: url)

        // Follow with a normal line that must still be parsed cleanly.
        try append(
            #"{"type":"assistant","message":{"role":"assistant","content":"after-oversized"}}"# + "\n",
            to: url
        )

        let exp = expectation(description: "normal line after oversized line emitted")
        collector.expect(exp) { $0.lastAssistantMessage == "after-oversized" }
        wait(for: [exp], timeout: 2.0)

        let deltas = collector.snapshot
        XCTAssertEqual(deltas.compactMap(\.lastAssistantMessage), ["after-oversized"])
    }

    func testDetachDuringDeleteGraceWindowDoesNotResurrectWatch() throws {
        let url = try makeTempFile(initialContents: "")
        defer { try? FileManager.default.removeItem(at: url) }

        let queue = DispatchQueue(label: "test.jsonl-tailer.detach-race")
        let tailer = JSONLTailer(queue: queue) { _ in }
        defer { tailer.detachAll() }

        tailer.attach(sessionId: "s1", filePath: url.path)
        XCTAssertEqual(tailer.activeSessionCount, 1)

        // Delete triggers the 50 ms delayed re-attach on `queue`.
        try FileManager.default.removeItem(at: url)
        // Recreate immediately so a resurrected attach would succeed if unguarded.
        try "".write(to: url, atomically: true, encoding: .utf8)
        tailer.detach(sessionId: "s1")

        // Wait past the 50 ms grace window.
        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertEqual(tailer.activeSessionCount, 0)
    }

    func testAttachDetectsExistingAndLiveAntigravityInterruptEventsViaDaemon() throws {
        // 1. Existing mid-thinking CANCELED PLANNER_RESPONSE at EOF is recovered on attach.
        let initial = #"""
        {"step_index":1152,"type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T09:12:14Z","content":"继续"}
        {"step_index":1153,"source":"MODEL","type":"PLANNER_RESPONSE","status":"CANCELED","created_at":"2026-12-26T09:23:24Z","thinking":"Structuring workspace..."}
        """# + "\n"
        let url = try makeTempFile(initialContents: initial)
        defer { try? FileManager.default.removeItem(at: url) }

        let collector = DeltaCollector()
        let queue = DispatchQueue(label: "test.jsonl-tailer.agy-interrupt")
        let tailer = JSONLTailer(queue: queue) { delta in
            collector.append(delta)
        }
        defer { tailer.detachAll() }

        let existingExp = expectation(description: "existing Antigravity CANCELED turn emitted on attach")
        collector.expect(existingExp) {
            $0.latestTurnEvent?.kind == .completed && $0.latestTurnEvent?.interrupted == true
        }
        tailer.attach(
            sessionId: "agy-int-1",
            filePath: url.path,
            existingTurnEventSource: "google-antigravity"
        )
        wait(for: [existingExp], timeout: 3.0)

        // 2. Live appended GENERIC CANCELED emits an interrupted completion immediately
        //    while GENERIC ERROR (recoverable tool error) is ignored.
        let liveGenericExp = expectation(description: "live Antigravity GENERIC CANCELED emitted")
        collector.expect(liveGenericExp) {
            $0.lastUserPrompt == "build"
                && $0.latestTurnEvent?.kind == .completed
                && $0.latestTurnEvent?.interrupted == true
        }
        try append(
            #"{"step_index":1154,"type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T09:30:00Z","content":"build"}"# + "\n"
            + #"{"step_index":1155,"type":"GENERIC","status":"ERROR","created_at":"2026-12-26T09:30:01Z","content":"file not found"}"# + "\n"
            + #"{"step_index":1156,"type":"GENERIC","status":"CANCELED","created_at":"2026-12-26T09:30:02Z","content":"Created At: 2026-12-26T17:30:02+08:00\nCompleted At: 2026-12-26T17:30:10+08:00\nStep was canceled"}"# + "\n",
            to: url
        )
        wait(for: [liveGenericExp], timeout: 3.0)
    }

    func testLatestRolloutTurnEventSkipsOversizedLine() throws {
        let url = try makeTempFile(initialContents: "")
        defer { try? FileManager.default.removeItem(at: url) }

        var content = #"{"timestamp":"2026-09-06T09:35:49.818Z","type":"event_msg","payload":{"type":"task_started"}}"# + "\n"
        content += #"{"type":"response_item","payload":""# + String(repeating: "z", count: 200_000) + #"\"}"# + "\n"
        content += #"{"type":"history_mutation"}"# + "\n"
        try content.write(to: url, atomically: true, encoding: .utf8)

        let event = try XCTUnwrap(
            TurnCompletion.codexRolloutLatestTurnEvent(atPath: url.path, maxLineBytes: 1024)
        )
        XCTAssertEqual(event.kind, .started)
    }

    func testStripPromptWrappersExtractsCursorUserQueryAndStripsMetadata() {
        let withTimestamp = """
        <timestamp>Monday, Nov 23, 2026, 11:31 AM (UTC+8)</timestamp>
        <user_query>
        把HFL里面的一些异常判断加上监控
        </user_query>
        """
        XCTAssertEqual(
            JSONLTailer.stripPromptWrappers(withTimestamp),
            "把HFL里面的一些异常判断加上监控"
        )

        let withImage = """
        [Image]
        <image_files>
        The following images were provided by the user:
        1. /tmp/example.jpg
        </image_files><timestamp>Monday, Nov 23, 2026, 11:33 AM (UTC+8)</timestamp>
        <user_query>
        Cursor的Agent展示的文案不太对： [Image #1] 
        </user_query>
        """
        XCTAssertEqual(
            JSONLTailer.stripPromptWrappers(withImage),
            "Cursor的Agent展示的文案不太对： [Image #1]"
        )

        let timestampOnlyPrefix = "<timestamp>Monday, Nov 23, 2026, 11:15 AM (UTC+8)</timestamp>\n那应该是第一个。帮我修复"
        XCTAssertEqual(
            JSONLTailer.stripPromptWrappers(timestampOnlyPrefix),
            "那应该是第一个。帮我修复"
        )

        let quotedTimestampInQuery = """
        <timestamp>Monday, Nov 23, 2026, 11:35 AM (UTC+8)</timestamp>
        <user_query>
        为什么会显示 <timestamp>Monday</timestamp>？
        </user_query>
        """
        XCTAssertEqual(
            JSONLTailer.stripPromptWrappers(quotedTimestampInQuery),
            "为什么会显示 <timestamp>Monday</timestamp>？"
        )
    }

    func testScanLinesParsesCursorTranscriptAndSkipsInternalToolCatalog() {
        let data = Data(#"""
        {"role":"user","message":{"content":[{"type":"text","text":"<dynamic_tool_catalog>\nThese dynamic tool namespaces were available.\n</dynamic_tool_catalog>"}]}}
        {"role":"user","message":{"content":[{"type":"text","text":"<timestamp>Monday, Nov 23, 2026, 11:15 AM (UTC+8)</timestamp>\n<user_query>\n那应该是第一个。帮我修复\n</user_query>"}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"Stripped <timestamp> and <user_query> wrappers."}]}}

        """#.utf8)

        let result = JSONLTailer.scanLines(data)

        XCTAssertEqual(result.delta.lastUserPrompt, "那应该是第一个。帮我修复")
        XCTAssertEqual(result.delta.lastAssistantMessage, "Stripped <timestamp> and <user_query> wrappers.")
    }

    func testScanLinesParsesCodexItemCompletedAndTurnEvents() {
        let data = Data(#"""
        {"timestamp":"2026-12-05T15:34:30.382Z","ordinal":1,"type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}
        {"timestamp":"2026-12-05T15:34:31.457Z","ordinal":12,"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"text","text":"hi"}]}}}
        {"timestamp":"2026-12-05T15:34:33.772Z","ordinal":13,"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","content":[{"type":"Text","text":"Hi! What would you like to work on?"}]}}}
        {"timestamp":"2026-12-05T15:34:35.353Z","ordinal":17,"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"Hi! What would you like to work on?"}}

        """#.utf8)

        let result = JSONLTailer.scanLines(data)

        XCTAssertEqual(result.delta.lastUserPrompt, "hi")
        XCTAssertEqual(result.delta.lastAssistantMessage, "Hi! What would you like to work on?")
        XCTAssertEqual(result.delta.latestTurnEvent?.kind, .completed)
    }

    func testScanLinesParsesCursorTurnEndedEventAndClearsOnNextMessage() {
        let finished = Data(#"""
        {"role":"user","message":{"content":[{"type":"text","text":"ping"}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"pong"}]}}
        {"type":"turn_ended","status":"success"}

        """#.utf8)

        let finishedResult = JSONLTailer.scanLines(finished)
        XCTAssertEqual(finishedResult.delta.lastAssistantMessage, "pong")
        XCTAssertEqual(finishedResult.delta.latestTurnEvent?.kind, .completed)

        let resumed = Data(#"""
        {"type":"turn_ended","status":"success"}
        {"role":"user","message":{"content":[{"type":"text","text":"next prompt"}]}}

        """#.utf8)

        let resumedResult = JSONLTailer.scanLines(resumed)
        XCTAssertEqual(resumedResult.delta.lastUserPrompt, "next prompt")
        XCTAssertNil(resumedResult.delta.latestTurnEvent)
    }

    func testAttachDetectsExistingAndLiveCursorTurnEndedEvents() throws {
        let initial = #"""
        {"role":"user","message":{"content":[{"type":"text","text":"first"}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"done"}]}}
        {"type":"turn_ended","status":"success"}
        """# + "\n"
        let url = try makeTempFile(initialContents: initial)
        defer { try? FileManager.default.removeItem(at: url) }

        let collector = DeltaCollector()
        let queue = DispatchQueue(label: "test.jsonl-tailer.cursor-turn-ended")
        let tailer = JSONLTailer(queue: queue) { delta in
            collector.append(delta)
        }
        defer { tailer.detachAll() }

        let existingExp = expectation(description: "existing Cursor turn_ended emitted on attach")
        collector.expect(existingExp) { $0.latestTurnEvent?.kind == .completed }

        tailer.attach(
            sessionId: "cursor-1",
            filePath: url.path,
            existingTurnEventSource: "cursor-cli"
        )
        wait(for: [existingExp], timeout: 2.0)

        // Append a second turn live and verify event-driven DispatchSource completion.
        let liveExp = expectation(description: "live Cursor turn_ended emitted")
        collector.expect(liveExp) {
            $0.lastAssistantMessage == "second-reply" && $0.latestTurnEvent?.kind == .completed
        }
        try append(
            #"{"role":"user","message":{"content":[{"type":"text","text":"second"}]}}"# + "\n"
            + #"{"role":"assistant","message":{"content":[{"type":"text","text":"second-reply"}]}}"# + "\n"
            + #"{"type":"turn_ended","status":"success"}"# + "\n",
            to: url
        )
        wait(for: [liveExp], timeout: 2.0)
    }

    func testCursorInPlaceTurnEndedOverwriteRewindsToReadNextUserPrompt() throws {
        let prefix = #"""
        {"role":"user","message":{"content":[{"type":"text","text":"first"}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"done"}]}}
        """# + "\n"
        let turnEnded = #"{"type":"turn_ended","status":"success"}"# + "\n"
        let url = try makeTempFile(initialContents: prefix + turnEnded)
        defer { try? FileManager.default.removeItem(at: url) }

        let collector = DeltaCollector()
        let queue = DispatchQueue(label: "test.jsonl-tailer.cursor-inplace-rewrite")
        let tailer = JSONLTailer(queue: queue) { delta in
            collector.append(delta)
        }
        defer { tailer.detachAll() }

        let existingExp = expectation(description: "existing Cursor turn_ended emitted on attach")
        collector.expect(existingExp) { $0.latestTurnEvent?.kind == .completed }

        tailer.attach(
            sessionId: "cursor-rewrite",
            filePath: url.path,
            existingTurnEventSource: "cursor-cli"
        )
        wait(for: [existingExp], timeout: 2.0)

        // Simulate Cursor's CliTranscriptWriter stripping the trailing turn_ended line
        // in place (same inode, larger final file size) and writing the next turn's user
        // prompt starting at the exact byte offset where turn_ended used to sit.
        let nextTurnExp = expectation(description: "overwritten turn_ended rewound to capture new user prompt")
        collector.expect(nextTurnExp) {
            $0.lastUserPrompt == "apply rule to all agents"
                && $0.lastAssistantMessage == "applied globally"
        }

        let rewritten = prefix
            + #"{"role":"user","message":{"content":[{"type":"text","text":"<timestamp>Mon</timestamp>\n<user_query>\napply rule to all agents\n</user_query>"}]}}"# + "\n"
            + #"{"role":"assistant","message":{"content":[{"type":"text","text":"applied globally"}]}}"# + "\n"
        let fh = try FileHandle(forWritingTo: url)
        try fh.seek(toOffset: 0)
        try fh.write(contentsOf: Data(rewritten.utf8))
        try fh.truncate(atOffset: UInt64(rewritten.utf8.count))
        try fh.close()

        wait(for: [nextTurnExp], timeout: 2.0)
    }

    func testScanLinesIgnoresPlannerResponseThinkingWithoutContent() {
        let thinkingOnly = Data(#"""
        {"step_index":93,"type":"USER_INPUT","content":"帮我做一下 Google 和 GitHub 一键登陆吧"}
        {"step_index":94,"type":"PLANNER_RESPONSE","thinking":"Initial thought assumed standard local credential caching would suffice.","tool_calls":[{"name":"write_file"}]}

        """#.utf8)

        let thinkingOnlyResult = JSONLTailer.scanLines(thinkingOnly)
        XCTAssertEqual(thinkingOnlyResult.delta.lastUserPrompt, "帮我做一下 Google 和 GitHub 一键登陆吧")
        XCTAssertNil(
            thinkingOnlyResult.delta.lastAssistantMessage,
            "Internal thinking text must never surface as visible assistant content"
        )

        let withReply = Data(#"""
        {"step_index":95,"type":"PLANNER_RESPONSE","thinking":"Wrapping up the summary.","content":"已完成 Google 和 GitHub 一键登录。"}

        """#.utf8)

        let withReplyResult = JSONLTailer.scanLines(withReply)
        XCTAssertEqual(withReplyResult.delta.lastAssistantMessage, "已完成 Google 和 GitHub 一键登录。")

        XCTAssertNil(JSONLTailer.visibleMessage(from: [
            "type": "assistant",
            "message": [
                "role": "assistant",
                "thinking": "Internal reasoning should stay hidden.",
            ],
        ]))
    }

    func testAppStateExtractTextContentSkipsThinkingAndReasoningBlocks() {
        let reasoningOnly: [[String: Any]] = [
            ["type": "reasoning", "text": "Internal reasoning should never surface."],
            ["type": "thinking", "text": "Hidden thought block."],
            ["type": "thought", "text": "Another hidden thought."],
        ]
        XCTAssertNil(AppState.extractTextContent(from: reasoningOnly))

        let reasoningThenReply: [[String: Any]] = [
            ["type": "reasoning", "text": "Internal reasoning should never surface."],
            ["type": "text", "text": "Visible final reply."],
        ]
        XCTAssertEqual(AppState.extractTextContent(from: reasoningThenReply), "Visible final reply.")
    }
}
