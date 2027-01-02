import Foundation
import SQLite3
import XCTest
@testable import AdeckHUD
@testable import AdeckCore

final class UpstreamStatusFixesTests: XCTestCase {
    // MARK: - OSC 7501 startup working -> idle does not notify completion

    @MainActor
    func testAgyStartupOSC7501WorkingToIdleDoesNotStampTurnEnd() {
        let state = AppState()
        let surfaceId = "SURFACE-AGY-BOOT"
        let oscKey = AppState.osc7501SessionKey(forSurfaceId: surfaceId)
        let t0 = Date(timeIntervalSince1970: 1_000)

        state.handleProgramStatus(
            surfaceId: surfaceId,
            report: ProgramStatusReport(state: .working, app: "agy", message: "Loading"),
            remoteHostId: nil,
            remoteHostName: nil,
            workingDirectory: "/tmp/repo",
            now: t0
        )
        XCTAssertEqual(state.sessions[oscKey]?.status, .running)
        XCTAssertNil(state.sessions[oscKey]?.turnEndedAt)

        state.handleProgramStatus(
            surfaceId: surfaceId,
            report: ProgramStatusReport(state: .idle, app: "agy"),
            remoteHostId: nil,
            remoteHostName: nil,
            workingDirectory: "/tmp/repo",
            now: t0.addingTimeInterval(0.2)
        )
        XCTAssertEqual(state.sessions[oscKey]?.status, .idle)
        XCTAssertNil(state.sessions[oscKey]?.turnEndedAt)
        XCTAssertNil(
            AgentStatusPresentationPolicy.reason(
                previous: .running,
                current: .idle,
                previousTurnEndedAt: nil,
                currentTurnEndedAt: state.sessions[oscKey]?.turnEndedAt
            )
        )
    }

    // MARK: - Antigravity PreToolUse observe-only contract (#339)

    func testAntigravityHookContractDefersPreToolUseToNativePrompt() {
        XCTAssertEqual(
            AntigravityHookContract.hookStdout(source: "google-antigravity", eventName: "PreToolUse"),
            #"{"decision":"allow"}"#
        )
        XCTAssertEqual(
            AntigravityHookContract.hookStdout(source: "agy", eventName: "PreToolUse"),
            #"{"decision":"allow"}"#
        )
        XCTAssertEqual(
            AntigravityHookContract.hookStdout(source: "gemini", eventName: "PreToolUse"),
            #"{"decision":"allow"}"#
        )
        XCTAssertNil(AntigravityHookContract.hookStdout(source: "google-antigravity", eventName: "PostToolUse"))
        XCTAssertNil(AntigravityHookContract.hookStdout(source: "google-antigravity", eventName: "Stop"))
        XCTAssertNil(AntigravityHookContract.hookStdout(source: "claude", eventName: "PreToolUse"))
        XCTAssertNil(AntigravityHookContract.hookStdout(source: "gemini", eventName: "BeforeTool"))
    }

    @MainActor
    func testHookServerRoutesAntigravityAndGeminiPreToolUseAsEvent() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreToolUse",
            "session_id": "conv-1",
            "_source": "gemini",
            "tool_name": "run_command",
        ])
        let event = try XCTUnwrap(HookEvent(from: data))
        XCTAssertEqual(HookServer.routeKind(for: event), .event)
    }

    // MARK: - Antigravity open tool call store reconciliation (#423)

    func testAntigravityToolCallStoreResolvesDatabasePathAndStates() throws {
        let path = AntigravityToolCallStore.databasePath(
            transcriptPath: "/Users/alice/.gemini/antigravity-cli/brain/conv-42/.system_generated/logs/transcript.jsonl",
            conversationId: "conv-42"
        )
        XCTAssertEqual(path, "/Users/alice/.gemini/antigravity-cli/conversations/conv-42.db")
        XCTAssertNil(
            AntigravityToolCallStore.databasePath(
                transcriptPath: "/Users/alice/.gemini/antigravity-cli/brain/other/.system_generated/logs/transcript.jsonl",
                conversationId: "conv-42"
            )
        )

        // State helper consumes the canonical daemon classification and never
        // invents a local fallback when daemon reconciliation is absent.
        XCTAssertEqual(
            AntigravityToolCallStore.state(
                openSteps: [5],
                steps: .init(statuses: [5: 9], lastStepIndex: 5, reconciledState: .waitingForUser(step: 5))
            ),
            .waitingForUser(step: 5)
        )
        XCTAssertEqual(
            AntigravityToolCallStore.state(
                openSteps: [5],
                steps: .init(statuses: [5: 9], lastStepIndex: 5, reconciledState: nil)
            ),
            .unknown
        )

        // End-to-end daemon classification via AntigravityStepReader across all 4 states.
        func readDaemonState(sql: String, openSteps: Set<Int>) throws -> AntigravityToolCallStore.State {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("agy-state-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let dbPath = dir.appendingPathComponent("conv.db").path
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
            XCTAssertEqual(
                sqlite3_exec(db, "CREATE TABLE steps (idx INTEGER PRIMARY KEY, status INTEGER NOT NULL); \(sql)", nil, nil, nil),
                SQLITE_OK
            )
            sqlite3_close_v2(db)
            let steps = try XCTUnwrap(AntigravityStepReader.read(databasePath: dbPath, steps: openSteps))
            return AntigravityToolCallStore.state(openSteps: openSteps, steps: steps)
        }

        XCTAssertEqual(
            try readDaemonState(sql: "INSERT INTO steps VALUES (5, 9);", openSteps: [5]),
            .waitingForUser(step: 5)
        )
        XCTAssertEqual(
            try readDaemonState(sql: "INSERT INTO steps VALUES (5, 6);", openSteps: [5]),
            .turnCut
        )
        XCTAssertEqual(
            try readDaemonState(sql: "INSERT INTO steps VALUES (5, 7), (6, 3);", openSteps: [5]),
            .unknown
        )
        XCTAssertEqual(
            try readDaemonState(sql: "INSERT INTO steps VALUES (5, 2);", openSteps: [5]),
            .running
        )
    }

    func testAntigravityStepReaderReadsSQLiteStepsTable() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-step-reader-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbPath = dir.appendingPathComponent("conv.db").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        XCTAssertEqual(
            sqlite3_exec(
                db,
                "CREATE TABLE steps (idx INTEGER PRIMARY KEY, status INTEGER NOT NULL); INSERT INTO steps VALUES (3, 3), (4, 9);",
                nil,
                nil,
                nil
            ),
            SQLITE_OK
        )
        sqlite3_close_v2(db)

        XCTAssertNotNil(AntigravityStepReader.stamp(databasePath: dbPath))
        let steps = try XCTUnwrap(AntigravityStepReader.read(databasePath: dbPath, steps: [4]))
        XCTAssertEqual(steps.statuses, [4: 9])
        XCTAssertEqual(steps.lastStepIndex, 4)
    }

    @MainActor
    func testAntigravityDeclinedToolCallSettlesIdleAsInterruptedWithoutTurnEnd() throws {
        let state = AppState()
        let preData = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreToolUse",
            "session_id": "agy-conv-1",
            "_source": "google-antigravity",
            "stepIdx": 7,
            "tool_name": "run_command",
            "tool_input": ["command": "rm -rf /tmp/x"],
        ])
        state.handleEvent(try XCTUnwrap(HookEvent(from: preData)))
        XCTAssertEqual(state.sessions["agy-conv-1"]?.status, .running)

        state.applyAntigravityToolCallState(.waitingForUser(step: 7), sessionId: "agy-conv-1")
        XCTAssertEqual(state.sessions["agy-conv-1"]?.status, .waitingApproval)

        state.applyAntigravityToolCallState(.turnCut, sessionId: "agy-conv-1")
        let session = try XCTUnwrap(state.sessions["agy-conv-1"])
        XCTAssertEqual(session.status, .idle)
        XCTAssertTrue(session.interrupted)
        XCTAssertNil(session.turnEndedAt)
        XCTAssertNil(session.currentTool)
    }

    @MainActor
    func testAntigravityAskQuestionExtractsQuestionAndTransitionsToWaitingQuestion() throws {
        let state = AppState()
        let preData = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreToolUse",
            "session_id": "agy-ask-1",
            "_source": "google-antigravity",
            "stepIdx": 12,
            "tool_name": "ask_question",
            "tool_input": [
                "questions": [
                    [
                        "question": "Which deployment target should we update?",
                        "options": ["Production", "Staging"],
                    ],
                    [
                        "question": "Should we restart the server?",
                        "options": ["Yes", "No"],
                    ],
                ],
            ],
        ])
        let event = try XCTUnwrap(HookEvent(from: preData))
        XCTAssertEqual(event.toolDescription, "Which deployment target should we update? (+1)")

        state.handleEvent(event)
        // Interactive question tools immediately transition to `.waitingQuestion`
        // so desktop/mobile do not show a stuck "Running" spinner while waiting.
        XCTAssertEqual(state.sessions["agy-ask-1"]?.status, .waitingQuestion)
        XCTAssertEqual(
            state.sessions["agy-ask-1"]?.toolDescription,
            "Which deployment target should we update? (+1)"
        )

        state.applyAntigravityToolCallState(.waitingForUser(step: 12), sessionId: "agy-ask-1")
        XCTAssertEqual(state.sessions["agy-ask-1"]?.status, .waitingQuestion)
        XCTAssertEqual(state.sessions["agy-ask-1"]?.currentTool, "ask_question")
        XCTAssertEqual(
            state.sessions["agy-ask-1"]?.toolDescription,
            "Which deployment target should we update? (+1)"
        )

        // Resuming execution clears the waitingQuestion state back to running.
        state.applyAntigravityToolCallState(.running, sessionId: "agy-ask-1")
        XCTAssertEqual(state.sessions["agy-ask-1"]?.status, .running)

        // Question tool completion via PostToolUse clears `.waitingQuestion` back to `.processing`.
        state.handleEvent(event)
        XCTAssertEqual(state.sessions["agy-ask-1"]?.status, .waitingQuestion)
        let postData = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PostToolUse",
            "session_id": "agy-ask-1",
            "_source": "google-antigravity",
            "stepIdx": 12,
            "tool_name": "ask_question",
        ])
        state.handleEvent(try XCTUnwrap(HookEvent(from: postData)))
        XCTAssertEqual(state.sessions["agy-ask-1"]?.status, .processing)
        XCTAssertNil(state.sessions["agy-ask-1"]?.currentTool)

        // Cancelled Antigravity transcript turn settles `.waitingQuestion` to idle.
        state.handleEvent(event)
        XCTAssertEqual(state.sessions["agy-ask-1"]?.status, .waitingQuestion)
        let cancelEvent = TranscriptTurnEvent(
            kind: .completed,
            timestamp: Date().addingTimeInterval(1),
            interrupted: true
        )
        XCTAssertTrue(
            AgentLifecyclePolicy.shouldCompleteTurnFromTranscript(
                source: "google-antigravity",
                status: .waitingQuestion,
                activeSubagentCount: 0,
                isRemote: false,
                turnStartedAt: state.sessions["agy-ask-1"]?.turnStartedAt,
                latestTurnEvent: cancelEvent
            )
        )
    }

    @MainActor
    func testAntigravityMidThinkingInterruptSettlesIdleWithoutCompletionNotify() throws {
        let state = AppState()
        let promptData = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "agy-think-int",
            "_source": "google-antigravity",
            "prompt": "继续",
        ])
        state.handleEvent(try XCTUnwrap(HookEvent(from: promptData)))
        XCTAssertEqual(state.sessions["agy-think-int"]?.status, .processing)

        // Simulate live interrupted delta streamed from `adeck-daemon` when `agy`
        // writes `PLANNER_RESPONSE` with `status: "CANCELED"` (thinking-only).
        let cancelEvent = TranscriptTurnEvent(
            kind: .completed,
            timestamp: Date().addingTimeInterval(1),
            interrupted: true
        )
        state.applyTranscriptDelta(ConversationTailDelta(
            sessionId: "agy-think-int",
            lastUserPrompt: nil,
            lastAssistantMessage: nil,
            latestTurnEvent: cancelEvent
        ))

        let session = try XCTUnwrap(state.sessions["agy-think-int"])
        XCTAssertEqual(session.status, .idle)
        XCTAssertTrue(session.interrupted)
        XCTAssertNil(session.turnEndedAt)
        XCTAssertNil(session.turnStartedAt)
        XCTAssertNil(
            AgentStatusPresentationPolicy.reason(
                previous: .processing,
                current: .idle,
                previousTurnEndedAt: nil,
                currentTurnEndedAt: session.turnEndedAt,
                interrupted: session.interrupted
            )
        )

        // A follow-up turn via PreInvocation clears `interrupted` and returns to `.processing`.
        let nextData = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreInvocation",
            "session_id": "agy-think-int",
            "_source": "google-antigravity",
            "invocationNum": 1,
        ])
        state.handleEvent(try XCTUnwrap(HookEvent(from: nextData)))
        XCTAssertEqual(state.sessions["agy-think-int"]?.status, .processing)
        XCTAssertEqual(state.sessions["agy-think-int"]?.interrupted, false)
    }

    func testAntigravityTurnCompletionHandlesCanceledAndIgnoresGenericErrorViaDaemon() throws {
        let canceledTail = #"""
        {"step_index":1152,"type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T09:12:14Z","content":"继续"}
        {"step_index":1153,"type":"PLANNER_RESPONSE","status":"CANCELED","created_at":"2026-12-26T09:23:24Z","thinking":"thinking"}
        """#
        let canceled = try XCTUnwrap(TurnCompletion.antigravityLatestCompletion(in: canceledTail))
        XCTAssertEqual(canceled.kind, .completed)
        XCTAssertTrue(canceled.interrupted)

        let genericErrorTail = #"""
        {"step_index":1,"type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T09:00:00Z","content":"check"}
        {"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-26T09:00:01Z","tool_calls":[{"name":"read_file"}]}
        {"step_index":3,"type":"GENERIC","status":"ERROR","created_at":"2026-12-26T09:00:02Z","content":"file does not exist"}
        """#
        XCTAssertNil(TurnCompletion.antigravityLatestCompletion(in: genericErrorTail))

        // Mid-thinking DB step check (empty open steps, last step status == 6).
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-step-cut-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbPath = dir.appendingPathComponent("conv.db").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        XCTAssertEqual(
            sqlite3_exec(
                db,
                "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER NOT NULL); INSERT INTO steps VALUES (1152, 132, 3), (1153, 15, 6);",
                nil,
                nil,
                nil
            ),
            SQLITE_OK
        )
        sqlite3_close_v2(db)

        let steps = try XCTUnwrap(AntigravityStepReader.read(databasePath: dbPath, steps: []))
        XCTAssertEqual(steps.lastStepIndex, 1153)
        XCTAssertEqual(steps.lastStepStatus, 6)
        XCTAssertEqual(steps.reconciledState, .turnCut)
        XCTAssertEqual(AntigravityToolCallStore.state(openSteps: [], steps: steps), .turnCut)
    }

    @MainActor
    func testAntigravityEarlyInterruptBeforePlannerResponseSettlesViaSummaryStatus() throws {
        let state = AppState()
        let sessionId = "agy-early-cancel"
        let preData = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreInvocation",
            "session_id": sessionId,
            "_source": "google-antigravity",
            "invocationNum": 0,
        ])
        state.handleEvent(try XCTUnwrap(HookEvent(from: preData)))
        XCTAssertEqual(state.sessions[sessionId]?.status, .processing)

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        state.sessions[sessionId]?.turnStartedAt = t0
        state.sessions[sessionId]?.lastActivity = t0

        let targets = [(sessionId: sessionId, conversationId: sessionId)]

        // 1. Summary transitions to RUNNING -> card stays processing and records running observation.
        let runningRow = AntigravitySummaryRow(
            title: nil,
            preview: "hi",
            status: "CASCADE_RUN_STATUS_RUNNING",
            notFullyIdle: true,
            hasWaitingSteps: false,
            killed: false
        )
        _ = state.applyAntigravitySummaries([sessionId: runningRow], for: targets, now: t0.addingTimeInterval(0.2))
        XCTAssertEqual(state.sessions[sessionId]?.status, .processing)
        XCTAssertTrue(state.antigravityObservedRunningInSummary.contains(sessionId))

        // 2. User hits Esc before any PLANNER_RESPONSE exists -> summary flips to IDLE.
        //    First observation holds briefly so a normal Stop hook would win first.
        let idleRow = AntigravitySummaryRow(
            title: nil,
            preview: "hi",
            status: "CASCADE_RUN_STATUS_IDLE",
            notFullyIdle: false,
            hasWaitingSteps: false,
            killed: false
        )
        let cancelObservedAt = t0.addingTimeInterval(0.9)
        _ = state.applyAntigravitySummaries([sessionId: idleRow], for: targets, now: cancelObservedAt)
        XCTAssertEqual(state.sessions[sessionId]?.status, .processing)

        // 3. After the Stop-hook grace elapses without Stop, card settles to interrupted idle
        //    with nil turnEndedAt so no false completion notification fires.
        _ = state.applyAntigravitySummaries(
            [sessionId: idleRow],
            for: targets,
            now: cancelObservedAt.addingTimeInterval(AppState.antigravityIdleSummaryStopGrace + 0.05)
        )
        let settled = try XCTUnwrap(state.sessions[sessionId])
        XCTAssertEqual(settled.status, .idle)
        XCTAssertTrue(settled.interrupted)
        XCTAssertNil(settled.turnStartedAt)
        XCTAssertNil(settled.turnEndedAt)
        XCTAssertNil(
            AgentStatusPresentationPolicy.reason(
                previous: .processing,
                current: .idle,
                previousTurnEndedAt: nil,
                currentTurnEndedAt: settled.turnEndedAt,
                interrupted: settled.interrupted
            )
        )
    }

    @MainActor
    func testAntigravityUltraFastInterruptAndWaitingGuardsInSummaryReconcile() throws {
        let state = AppState()
        let sessionId = "agy-fast-cancel"
        let preData = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreInvocation",
            "session_id": sessionId,
            "_source": "google-antigravity",
            "invocationNum": 0,
        ])
        state.handleEvent(try XCTUnwrap(HookEvent(from: preData)))
        let t0 = Date(timeIntervalSince1970: 1_800_000_100)
        state.sessions[sessionId]?.turnStartedAt = t0
        state.sessions[sessionId]?.lastActivity = t0
        let targets = [(sessionId: sessionId, conversationId: sessionId)]

        let idleRow = AntigravitySummaryRow(
            title: nil,
            preview: "hi",
            status: "CASCADE_RUN_STATUS_IDLE",
            notFullyIdle: false,
            hasWaitingSteps: false,
            killed: false
        )

        // Even if the watcher never observed RUNNING (e.g. 47ms cancel), do NOT
        // false-idle immediately at turn start before the settle window elapses.
        _ = state.applyAntigravitySummaries([sessionId: idleRow], for: targets, now: t0.addingTimeInterval(0.3))
        XCTAssertEqual(state.sessions[sessionId]?.status, .processing)

        // Waiting steps in summary must never be classified as fully idle.
        let waitingRow = AntigravitySummaryRow(
            title: nil,
            preview: "hi",
            status: "CASCADE_RUN_STATUS_IDLE",
            notFullyIdle: false,
            hasWaitingSteps: true,
            killed: false
        )
        XCTAssertFalse(waitingRow.isFullyIdle)
        XCTAssertTrue(waitingRow.isActivelyRunning)
        _ = state.applyAntigravitySummaries([sessionId: waitingRow], for: targets, now: t0.addingTimeInterval(3.0))
        XCTAssertEqual(state.sessions[sessionId]?.status, .processing)

        // Reset running observation so we test the pure settle-window path.
        state.antigravityObservedRunningInSummary.remove(sessionId)
        _ = state.applyAntigravitySummaries(
            [sessionId: idleRow],
            for: targets,
            now: t0.addingTimeInterval(AppState.antigravityIdleSummarySettleTime + 0.1)
        )
        XCTAssertEqual(state.sessions[sessionId]?.status, .idle)
        XCTAssertEqual(state.sessions[sessionId]?.interrupted, true)
        XCTAssertNil(state.sessions[sessionId]?.turnEndedAt)
    }

    @MainActor
    func testAntigravityStopHookWinsOverSummaryIdleGrace() throws {
        let state = AppState()
        let sessionId = "agy-normal-stop"
        let preData = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreInvocation",
            "session_id": sessionId,
            "_source": "google-antigravity",
            "invocationNum": 0,
        ])
        state.handleEvent(try XCTUnwrap(HookEvent(from: preData)))
        let t0 = Date(timeIntervalSince1970: 1_800_000_200)
        state.sessions[sessionId]?.turnStartedAt = t0
        state.sessions[sessionId]?.lastActivity = t0
        let targets = [(sessionId: sessionId, conversationId: sessionId)]

        let runningRow = AntigravitySummaryRow(
            title: nil,
            preview: "hi",
            status: "CASCADE_RUN_STATUS_RUNNING",
            notFullyIdle: true,
            hasWaitingSteps: false,
            killed: false
        )
        let idleRow = AntigravitySummaryRow(
            title: nil,
            preview: "hi",
            status: "CASCADE_RUN_STATUS_IDLE",
            notFullyIdle: false,
            hasWaitingSteps: false,
            killed: false
        )

        _ = state.applyAntigravitySummaries([sessionId: runningRow], for: targets, now: t0.addingTimeInterval(0.2))
        // Summary flips to IDLE 50ms before Stop arrives: grace period keeps card processing.
        _ = state.applyAntigravitySummaries([sessionId: idleRow], for: targets, now: t0.addingTimeInterval(2.0))
        XCTAssertEqual(state.sessions[sessionId]?.status, .processing)

        // Stop hook arrives normally and completes the turn with turnEndedAt stamped.
        let stopData = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "Stop",
            "session_id": sessionId,
            "_source": "google-antigravity",
            "fullyIdle": true,
            "terminationReason": "NORMAL",
        ])
        state.handleEvent(try XCTUnwrap(HookEvent(from: stopData)))
        let completed = try XCTUnwrap(state.sessions[sessionId])
        XCTAssertEqual(completed.status, .idle)
        XCTAssertFalse(completed.interrupted)
        XCTAssertNotNil(completed.turnEndedAt)
    }

    @MainActor
    func testAntigravityRepeatedPreInvocationDoesNotDuplicateUserPrompt() throws {
        let state = AppState()
        let sessionId = "agy-repeat-pre"
        let meta = HookTransportMetadata(
            source: "google-antigravity",
            event: "PreInvocation",
            immediateParentPID: 100,
            workingDirectory: "/tmp/repo",
            tty: nil,
            environment: [:]
        )

        func normalizedPreInvocation() throws -> HookEvent {
            let raw = try JSONSerialization.data(withJSONObject: [
                "hook_event_name": "PreInvocation",
                "session_id": sessionId,
                "invocationNum": 0,
                "lastUserInput": "Fix truncation bug",
            ])
            let normalized = try XCTUnwrap(HookRequestNormalizer.normalize(payload: raw, metadata: meta, ancestry: []))
            return try XCTUnwrap(HookEvent(from: normalized))
        }

        state.handleEvent(try normalizedPreInvocation())

        let stop1 = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "Stop",
            "session_id": sessionId,
            "_source": "google-antigravity",
            "last_assistant_message": "Running repro...",
            "fullyIdle": true,
        ])
        state.handleEvent(try XCTUnwrap(HookEvent(from: stop1)))

        // Background task wakeup re-fires PreInvocation(invocationNum: 0) with the same lastUserInput.
        state.handleEvent(try normalizedPreInvocation())

        let stop2 = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "Stop",
            "session_id": sessionId,
            "_source": "google-antigravity",
            "last_assistant_message": "Done fixing.",
            "fullyIdle": true,
        ])
        state.handleEvent(try XCTUnwrap(HookEvent(from: stop2)))

        let session = try XCTUnwrap(state.sessions[sessionId])
        let userMsgs = session.recentMessages.filter(\.isUser)
        XCTAssertEqual(userMsgs.count, 1)
        XCTAssertEqual(userMsgs.first?.text, "Fix truncation bug")
    }

    // MARK: - Interrupted turn suppresses completion chime & enqueueCompletion

    func testInterruptedStopEmitsNoCompletionSoundOrStatusNotify() throws {
        var sessions: [String: SessionSnapshot] = [:]
        let start = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "s-int",
            "_source": "claude",
            "prompt": "do work",
        ])))
        _ = reduceEvent(sessions: &sessions, event: start, maxHistory: 20)

        let stop = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "Stop",
            "session_id": "s-int",
            "_source": "claude",
            "stop_reason": "user",
        ])))
        let effects = reduceEvent(sessions: &sessions, event: stop, maxHistory: 20)
        XCTAssertEqual(sessions["s-int"]?.status, .idle)
        XCTAssertEqual(sessions["s-int"]?.interrupted, true)
        XCTAssertFalse(effects.contains { if case .playSound("Stop") = $0 { return true } else { return false } })
        XCTAssertNil(
            AgentStatusPresentationPolicy.reason(
                previous: .processing,
                current: .idle,
                previousTurnEndedAt: nil,
                currentTurnEndedAt: sessions["s-int"]?.turnEndedAt,
                interrupted: sessions["s-int"]?.interrupted == true
            )
        )
    }

    // MARK: - Out-of-order PostToolUse preserves currently running tool

    func testLatePostToolUseDoesNotClearNewerRunningTool() throws {
        var sessions: [String: SessionSnapshot] = [:]
        let preA = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreToolUse",
            "session_id": "s-ooo",
            "_source": "claude",
            "tool_use_id": "tool-A",
            "tool_name": "Read",
            "tool_input": ["file_path": "/a.swift"],
        ])))
        let preB = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreToolUse",
            "session_id": "s-ooo",
            "_source": "claude",
            "tool_use_id": "tool-B",
            "tool_name": "Bash",
            "tool_input": ["command": "swift test"],
        ])))
        let latePostA = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PostToolUse",
            "session_id": "s-ooo",
            "_source": "claude",
            "tool_use_id": "tool-A",
            "tool_name": "Read",
            "tool_input": ["file_path": "/a.swift"],
        ])))

        _ = reduceEvent(sessions: &sessions, event: preA, maxHistory: 20)
        _ = reduceEvent(sessions: &sessions, event: preB, maxHistory: 20)
        _ = reduceEvent(sessions: &sessions, event: latePostA, maxHistory: 20)

        let session = try XCTUnwrap(sessions["s-ooo"])
        XCTAssertEqual(session.status, .running)
        XCTAssertEqual(session.currentTool, "Bash")
        XCTAssertEqual(session.currentToolUseId, "tool-B")
        XCTAssertEqual(session.toolHistory.last?.tool, "Read")
    }

    // MARK: - Claude idle background compaction (#388)

    @MainActor
    func testClaudeIdleBackgroundCompactionLeavesFinishedCardIdle() throws {
        let state = AppState()
        let prompt = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "claude-idle",
            "_source": "claude",
            "prompt": "hello",
        ])))
        let stop = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "Stop",
            "session_id": "claude-idle",
            "_source": "claude",
            "last_assistant_message": "done!",
        ])))
        state.handleEvent(prompt)
        state.handleEvent(stop)
        XCTAssertEqual(state.sessions["claude-idle"]?.status, .idle)

        let autoPreCompact = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreCompact",
            "session_id": "claude-idle",
            "_source": "claude",
            "trigger": "auto",
        ])))
        let summarySubagentStop = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "SubagentStop",
            "session_id": "claude-idle",
            "agent_id": "summary-writer",
            "_source": "claude",
        ])))
        let compactSessionStart = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "SessionStart",
            "session_id": "claude-idle",
            "_source": "claude",
            "source": "compact",
        ])))
        state.handleEvent(autoPreCompact)
        state.handleEvent(summarySubagentStop)
        state.handleEvent(compactSessionStart)

        XCTAssertEqual(state.sessions["claude-idle"]?.status, .idle)
        XCTAssertEqual(state.sessions["claude-idle"]?.lastAssistantMessage, "done!")

        // Manual /compact on an idle card still wakes it.
        let manualPreCompact = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreCompact",
            "session_id": "claude-idle",
            "_source": "claude",
            "trigger": "manual",
        ])))
        state.handleEvent(manualPreCompact)
        XCTAssertEqual(state.sessions["claude-idle"]?.status, .processing)
    }

    // MARK: - Subagent failure & approval trust boundary

    @MainActor
    func testSubagentStopFailureDoesNotMarkParentSessionIdle() throws {
        let state = AppState()
        let prompt = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "parent-1",
            "_source": "claude",
            "prompt": "run subagent",
        ])))
        state.handleEvent(prompt)
        state.sessions["parent-1"]?.status = .waitingApproval

        let subagentStopFailure = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "StopFailure",
            "session_id": "parent-1",
            "agent_id": "child-1",
            "_source": "claude",
        ])))
        state.handleEvent(subagentStopFailure)

        XCTAssertEqual(state.sessions["parent-1"]?.status, .processing)
    }

    @MainActor
    func testOrphanPermissionOnlyDropsForSameAgentWithNoDecision() async throws {
        let state = AppState()
        let permEvent = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PermissionRequest",
            "session_id": "perm-1",
            "_source": "claude",
            "tool_name": "Bash",
            "tool_input": ["command": "echo hi"],
        ])))

        let answerTask = Task { @MainActor in
            await withCheckedContinuation { continuation in
                state.handlePermissionRequest(permEvent, continuation: continuation)
            }
        }
        await Task.yield()
        XCTAssertEqual(state.permissionQueue.count, 1)

        // A subagent's Read must NOT drop or approve the parent's Bash permission.
        let subagentRead = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PostToolUse",
            "session_id": "perm-1",
            "agent_id": "bg-sub",
            "_source": "claude",
            "tool_name": "Read",
        ])))
        state.resolveOrphanPermissionsOnActivity(subagentRead)
        XCTAssertEqual(state.permissionQueue.count, 1)

        // The parent's matching Bash PostToolUse drops it with `{}` (never `allow`).
        let matchingPost = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PostToolUse",
            "session_id": "perm-1",
            "_source": "claude",
            "tool_name": "Bash",
            "tool_input": ["command": "echo hi"],
        ])))
        state.resolveOrphanPermissionsOnActivity(matchingPost)
        XCTAssertTrue(state.permissionQueue.isEmpty)

        let answer = await answerTask.value
        XCTAssertEqual(String(data: answer, encoding: .utf8), "{}")
    }

    // MARK: - Shared app-server daemon protection (Codex & TRAE CLI)

    func testShortSourceTokensRequirePathBoundary() {
        // `pi` must not claim unrelated directories whose names merely start with "pi".
        XCTAssertNotEqual(
            CLIProcessResolver.inferSource(ancestry: [
                (pid: 1, executablePath: "/Users/test/tmp/pipeline-cache/mock-bin/traex")
            ]),
            "pi"
        )
        XCTAssertEqual(
            CLIProcessResolver.inferSource(ancestry: [
                (pid: 1, executablePath: "/Users/test/tmp/pipeline-cache/mock-bin/traex")
            ]),
            "traecli"
        )
        XCTAssertEqual(
            CLIProcessResolver.inferSource(ancestry: [
                (pid: 1, executablePath: "/Users/test/.local/bin/pi")
            ]),
            "pi"
        )
        XCTAssertEqual(
            CLIProcessResolver.inferSource(ancestry: [
                (pid: 1, executablePath: "/opt/homebrew/bin/node /usr/local/lib/node_modules/pi/dist/cli.js")
            ]),
            "pi"
        )
        XCTAssertNil(
            CLIProcessResolver.inferSource(ancestry: [
                (pid: 1, executablePath: "/Users/test/projects/api-server/bin/tool")
            ])
        )
    }

    func testSharedAppServerDaemonsAreNotTrackedOrTerminated() throws {
        XCTAssertTrue(
            CLIProcessResolver.isCodexAppServerDaemon(
                arguments: ["codex", "app-server", "--listen", "unix:///tmp/codex.sock", "--managed-daemon"]
            )
        )
        XCTAssertFalse(
            CLIProcessResolver.isCodexAppServerDaemon(
                arguments: ["codex", "app-server", "--listen", "stdio://"]
            )
        )
        XCTAssertTrue(
            CLIProcessResolver.runsCodexServer(["codex", "--profile", "p", "app-server"])
        )
        XCTAssertFalse(
            CLIProcessResolver.runsCodexServer(["codex", "-C", "app-server"])
        )
        XCTAssertTrue(
            CLIProcessResolver.isTraeCliAppServer(arguments: ["traex", "app-server", "daemon"])
        )
        XCTAssertFalse(
            CLIProcessResolver.isTraeCliAppServer(arguments: ["traex", "app_server"])
        )

        // HookRequestNormalizer untracks Codex daemon hooks and marks `_app_server_daemon`.
        let payload = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "codex-1",
            "prompt": "hi",
        ])
        let metadata = HookTransportMetadata(
            source: "codex",
            event: nil,
            immediateParentPID: 500,
            workingDirectory: "/tmp/proj",
            tty: nil,
            environment: [:]
        )
        let normalizedData = try XCTUnwrap(HookRequestNormalizer.normalize(
            payload: payload,
            metadata: metadata,
            ancestry: [(pid: 500, executablePath: "/Users/u/.codex/packages/app-server-daemon/codex")],
            argumentsProvider: { _ in ["codex", "app-server", "--listen", "unix:///tmp/c.sock", "--managed-daemon"] }
        ))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: normalizedData) as? [String: Any])
        XCTAssertEqual(json["_ppid"] as? Int, 0)
        XCTAssertEqual(json[SessionSnapshot.appServerDaemonKey] as? Bool, true)

        // Orphan sweep never SIGTERMs Codex or TRAE CLI shared app-server daemons.
        var codexSession = SessionSnapshot()
        codexSession.source = "codex"
        XCTAssertFalse(AppState.shouldTerminateOrphanedProcess(
            session: codexSession,
            pid: 500,
            executablePath: { _ in "/opt/homebrew/bin/codex" },
            arguments: { _ in ["codex", "app-server", "--listen", "unix:///tmp/c.sock"] }
        ))

        var traeSession = SessionSnapshot()
        traeSession.source = "traecli"
        XCTAssertFalse(AppState.shouldTerminateOrphanedProcess(
            session: traeSession,
            pid: 501,
            executablePath: { _ in "/Users/u/.local/bin/traex" },
            arguments: { _ in ["traex", "app-server", "daemon"] }
        ))
    }

    // MARK: - OSC 7501 prompt-return & local shell ghost card prevention

    @MainActor
    func testPromptStartRemovesIdleSyntheticOSC7501CardAndProgramState() {
        let state = AppState()
        let surfaceId = "C61EE6C3-E6CB-4B91-981B-E0F3D0DDF0BB"
        let oscKey = AppState.osc7501SessionKey(forSurfaceId: surfaceId)
        let t0 = Date(timeIntervalSince1970: 2_000)

        state.handleProgramStatus(
            surfaceId: surfaceId,
            report: ProgramStatusReport(state: .idle, app: "antigravity"),
            remoteHostId: nil,
            remoteHostName: nil,
            workingDirectory: "/tmp/repo",
            foregroundPid: nil,
            foregroundExecutablePath: "/Users/test/.local/bin/agy",
            now: t0
        )
        XCTAssertNotNil(state.sessions[oscKey])
        XCTAssertEqual(state.sessions[oscKey]?.source, "google-antigravity")
        XCTAssertNotNil(state.programStatusStates[surfaceId])

        // Returning to a shell prompt (OSC 133;A) drops the synthetic card even when idle/done.
        state.handlePromptStart(surfaceId: surfaceId, now: t0.addingTimeInterval(5))
        XCTAssertNil(state.sessions[oscKey])
        XCTAssertNil(state.programStatusStates[surfaceId])
    }

    @MainActor
    func testLocalOSC7501IgnoredWhenInteractiveShellOwnsForeground() {
        let state = AppState()
        let surfaceId = "SURFACE-LOCAL-SHELL"
        let oscKey = AppState.osc7501SessionKey(forSurfaceId: surfaceId)

        // Trailing OSC 7501 frame arriving after CLI already exited back to zsh must not create a card.
        state.handleProgramStatus(
            surfaceId: surfaceId,
            report: ProgramStatusReport(state: .idle, app: "antigravity"),
            remoteHostId: nil,
            remoteHostName: nil,
            workingDirectory: "/tmp/repo",
            foregroundPid: 3049,
            foregroundExecutablePath: "/bin/zsh"
        )
        XCTAssertNil(state.sessions[oscKey])
        XCTAssertNil(state.programStatusStates[surfaceId])
    }

    @MainActor
    func testChannelDiscoveryIgnoresOSC7501SessionInBareLocalShell() {
        let terminal = ChannelTerminalIdentity(
            surfaceID: "C61EE6C3-E6CB-4B91-981B-E0F3D0DDF0BB",
            coreSurfaceID: "6607223592398474617",
            foregroundPID: 3049,
            executablePath: "/bin/zsh",
            arguments: ["-zsh"],
            processes: [
                ChannelProcessIdentity(pid: 3049, executablePath: "/bin/zsh", arguments: ["-zsh"]),
            ],
            title: "…/Projects/Personal/agentic-tty",
            cwd: "/Users/test/agentic-tty"
        )
        var oscSession = SessionSnapshot()
        oscSession.telemetryOrigin = .osc7501
        oscSession.source = "antigravity"
        oscSession.adeckSurfaceId = terminal.surfaceID

        XCTAssertTrue(
            ChannelCoordinator.discoverLocalAgents(
                terminals: [terminal],
                sessions: ["osc7501:\(terminal.surfaceID)": oscSession]
            ).isEmpty
        )
    }

    // MARK: - Same-process in-place conversation switch (/new, /resume)

    @MainActor
    func testInPlaceConversationSwitchSupersedesIdleSiblingOnSameProcessAndSurface() throws {
        let state = AppState()
        let surfaceId = "3F96A440-A9C0-4AB7-BCF1-F31721D80C8D"
        let t0 = Date(timeIntervalSince1970: 3_000)
        let syntheticPid: Int32 = 999_5308
        let otherSyntheticPid: Int32 = 999_13494

        var previous = SessionSnapshot(startTime: t0)
        previous.source = "google-antigravity"
        previous.status = .idle
        previous.cliPid = syntheticPid
        previous.adeckSurfaceId = surfaceId
        previous.lastActivity = t0.addingTimeInterval(10)
        state.sessions["old-conv"] = previous

        // Second tab running a different agy PID in the same repo must remain untouched.
        var otherTab = SessionSnapshot(startTime: t0)
        otherTab.source = "google-antigravity"
        otherTab.status = .idle
        otherTab.cliPid = otherSyntheticPid
        otherTab.adeckSurfaceId = "16B156DF-AACF-4A81-8C20-DB5E523BB682"
        state.sessions["other-tab-conv"] = otherTab

        let promptPayload = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "new-conv",
            "_source": "google-antigravity",
            "_ppid": Int(syntheticPid),
            "_adeck_surface_id": surfaceId,
            "cwd": "/tmp/repo",
            "prompt": "new conversation",
        ])
        state.handleEvent(try XCTUnwrap(HookEvent(from: promptPayload)))

        XCTAssertNil(state.sessions["old-conv"])
        XCTAssertNotNil(state.sessions["new-conv"])
        XCTAssertNotNil(state.sessions["other-tab-conv"])
    }

    func testSupersededSameProcessHelperProtectsActiveParentAndDeduplicatesRestored() {
        let t0 = Date(timeIntervalSince1970: 4_000)
        let surfaceId = "SURFACE-A"

        var runningParent = SessionSnapshot(startTime: t0)
        runningParent.source = "google-antigravity"
        runningParent.status = .running
        runningParent.cliPid = 5308
        runningParent.cliStartTime = t0
        runningParent.adeckSurfaceId = surfaceId

        XCTAssertTrue(
            InternalSessionRouting.supersededSameProcessSessionIds(
                incomingSessionId: "possible-child",
                source: "google-antigravity",
                cliPid: 5308,
                cliStartTime: t0,
                surfaceId: surfaceId,
                isRemote: false,
                isNativeAppMode: false,
                sessions: ["parent": runningParent]
            ).isEmpty
        )

        var olderIdle = runningParent
        olderIdle.status = .idle
        olderIdle.lastActivity = t0.addingTimeInterval(10)

        var newerIdle = runningParent
        newerIdle.status = .idle
        newerIdle.lastActivity = t0.addingTimeInterval(120)

        XCTAssertEqual(
            InternalSessionRouting.duplicateRestoredSameProcessSessionIds(
                sessions: ["older": olderIdle, "newer": newerIdle]
            ),
            ["older"]
        )
    }

    // MARK: - Concurrent same-workspace discovery crosstalk prevention

    @MainActor
    func testDiscoveredCursorSessionCannotDeleteOrStealConcurrentTabSession() {
        let state = AppState()
        let livePid = ProcessInfo.processInfo.processIdentifier
        let t0 = Date(timeIntervalSince1970: 5_000)

        var tab1 = SessionSnapshot(startTime: t0)
        tab1.source = "cursor-cli"
        tab1.status = .running
        tab1.cwd = "/tmp/shared-workspace"
        tab1.cliPid = livePid
        tab1.adeckSurfaceId = "SURFACE-TAB-1"
        tab1.providerSessionId = "session-tab-1"
        tab1.lastUserPrompt = "run iOS test"
        tab1.lastActivity = t0.addingTimeInterval(60)
        state.sessions["session-tab-1"] = tab1

        var tab2 = SessionSnapshot(startTime: t0.addingTimeInterval(10))
        tab2.source = "cursor-cli"
        tab2.status = .idle
        tab2.cwd = "/tmp/shared-workspace"
        tab2.cliPid = livePid + 1
        tab2.adeckSurfaceId = "SURFACE-TAB-2"
        tab2.providerSessionId = "session-tab-2"
        tab2.lastUserPrompt = "read wiki doc"
        tab2.lastActivity = t0.addingTimeInterval(50)
        state.sessions["session-tab-2"] = tab2

        // Simulate a misattributed discovery where Tab 2's PID/surface claims Tab 1's transcript.
        let misattributed = AppState.DiscoveredSession(
            sessionId: "session-tab-1",
            cwd: "/tmp/shared-workspace",
            tty: nil,
            model: "gemini-4-neon",
            pid: livePid + 1,
            modifiedAt: t0.addingTimeInterval(70),
            recentMessages: [ChatMessage(isUser: true, text: "run iOS test")],
            source: "cursor-cli",
            transcriptPath: "/tmp/shared-workspace/session-tab-1.jsonl",
            adeckSurfaceId: "SURFACE-TAB-2"
        )
        state.integrateDiscovered([misattributed])

        XCTAssertNotNil(state.sessions["session-tab-1"])
        XCTAssertEqual(state.sessions["session-tab-1"]?.adeckSurfaceId, "SURFACE-TAB-1")
        XCTAssertEqual(state.sessions["session-tab-1"]?.cliPid, livePid)
        XCTAssertEqual(state.sessions["session-tab-2"]?.providerSessionId, "session-tab-2")
        XCTAssertEqual(state.sessions["session-tab-2"]?.lastUserPrompt, "read wiki doc")
    }

    @MainActor
    func testDiscoveredSessionWithConflictingPidDoesNotOverwriteLiveSurfaceId() {
        let state = AppState()
        let livePid = ProcessInfo.processInfo.processIdentifier
        let t0 = Date(timeIntervalSince1970: 6_000)

        var existing = SessionSnapshot(startTime: t0)
        existing.source = "codex"
        existing.status = .running
        existing.cwd = "/tmp/shared-workspace"
        existing.cliPid = livePid
        existing.adeckSurfaceId = "SURFACE-TAB-1"
        existing.providerSessionId = "codex-session-1"
        existing.transcriptPath = "/tmp/codex-session-1.jsonl"
        state.sessions["codex-session-1"] = existing

        let conflicting = AppState.DiscoveredSession(
            sessionId: "codex-session-1",
            cwd: "/tmp/shared-workspace",
            tty: nil,
            model: nil,
            pid: livePid + 999,
            modifiedAt: t0.addingTimeInterval(20),
            recentMessages: [],
            source: "codex",
            transcriptPath: "/tmp/codex-session-1.jsonl",
            adeckSurfaceId: "SURFACE-TAB-2"
        )
        state.integrateDiscovered([conflicting])

        XCTAssertEqual(state.sessions["codex-session-1"]?.cliPid, livePid)
        XCTAssertEqual(state.sessions["codex-session-1"]?.adeckSurfaceId, "SURFACE-TAB-1")
    }

    @MainActor
    func testDiscoveredDedupDoesNotOverwriteDistinctTranscriptOrProviderId() {
        let state = AppState()
        let livePid = ProcessInfo.processInfo.processIdentifier
        let t0 = Date(timeIntervalSince1970: 7_000)

        var existing = SessionSnapshot(startTime: t0)
        existing.source = "codex"
        existing.status = .idle
        existing.cwd = "/tmp/shared-workspace"
        existing.cliPid = livePid
        existing.adeckSurfaceId = "SURFACE-TAB-2"
        existing.providerSessionId = "session-tab-2"
        existing.transcriptPath = "/tmp/session-tab-2.jsonl"
        existing.lastUserPrompt = "original prompt"
        state.sessions["session-tab-2"] = existing

        // Discovery erroneously pairs a different conversation transcript with Tab 2's PID.
        let mismatched = AppState.DiscoveredSession(
            sessionId: "session-tab-1",
            cwd: "/tmp/shared-workspace",
            tty: nil,
            model: nil,
            pid: livePid,
            modifiedAt: t0.addingTimeInterval(30),
            recentMessages: [ChatMessage(isUser: true, text: "other tab prompt")],
            source: "codex",
            transcriptPath: "/tmp/session-tab-1.jsonl",
            adeckSurfaceId: "SURFACE-TAB-2"
        )
        state.integrateDiscovered([mismatched])

        XCTAssertEqual(state.sessions["session-tab-2"]?.providerSessionId, "session-tab-2")
        XCTAssertEqual(state.sessions["session-tab-2"]?.transcriptPath, "/tmp/session-tab-2.jsonl")
        XCTAssertEqual(state.sessions["session-tab-2"]?.lastUserPrompt, "original prompt")
    }

    func testDiscoveryProcessCacheDeduplicatesPathAndArgsLookupsIncludingNegatives() {
        let cache = AppState.DiscoveryProcessCache()
        var pathCalls = 0
        var argCalls = 0
        var nilCalls = 0

        for _ in 0..<11 {
            let path = cache.executablePath(for: 4242) {
                pathCalls += 1
                return "/usr/local/bin/claude"
            }
            XCTAssertEqual(path, "/usr/local/bin/claude")

            let args = cache.processArgs(for: 4242) {
                argCalls += 1
                return ["claude", "--resume", "abc"]
            }
            XCTAssertEqual(args, ["claude", "--resume", "abc"])

            let missing = cache.executablePath(for: 9999) {
                nilCalls += 1
                return nil
            }
            XCTAssertNil(missing)
        }

        XCTAssertEqual(pathCalls, 1)
        XCTAssertEqual(argCalls, 1)
        XCTAssertEqual(nilCalls, 1)
    }

    @MainActor
    func testApplyTranscriptDeltaPreservesOrderedInterleavingAndHookRace() throws {
        // 1. Single delta carrying `[Assistant(A1), User(U2)]` over `[User(U1)]`
        // must yield `[U1, A1, U2]`, never `[U1, U2, A1]`.
        let state = AppState()
        let p1 = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "order-1",
            "_source": "claude",
            "prompt": "U1",
        ])
        state.handleEvent(try XCTUnwrap(HookEvent(from: p1)))

        state.applyTranscriptDelta(ConversationTailDelta(
            sessionId: "order-1",
            lastUserPrompt: "U2",
            lastAssistantMessage: "A1",
            messages: [
                ConversationTailMessage(isUser: false, text: "A1"),
                ConversationTailMessage(isUser: true, text: "U2"),
            ]
        ))

        XCTAssertEqual(
            state.sessions["order-1"]?.recentMessages.map { ($0.isUser ? "U:" : "A:") + $0.text },
            ["U:U1", "A:A1", "U:U2"]
        )

        // 2. Hook-vs-tailer race: `UserPromptSubmit(U2)` arrives BEFORE the tailer
        // flushes `[Assistant(A1), User(U2), Assistant(A2)]`. Replaying the delta
        // must place `A1` before `U2` and `A2` after `U2`.
        let p1Race = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "order-race",
            "_source": "claude",
            "prompt": "U1",
        ])
        let p2Race = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "order-race",
            "_source": "claude",
            "prompt": "U2",
        ])
        state.handleEvent(try XCTUnwrap(HookEvent(from: p1Race)))
        state.handleEvent(try XCTUnwrap(HookEvent(from: p2Race)))
        XCTAssertEqual(
            state.sessions["order-race"]?.recentMessages.map { ($0.isUser ? "U:" : "A:") + $0.text },
            ["U:U1", "U:U2"]
        )

        state.applyTranscriptDelta(ConversationTailDelta(
            sessionId: "order-race",
            lastUserPrompt: "U2",
            lastAssistantMessage: "A2",
            messages: [
                ConversationTailMessage(isUser: false, text: "A1"),
                ConversationTailMessage(isUser: true, text: "U2"),
                ConversationTailMessage(isUser: false, text: "A2"),
            ]
        ))
        XCTAssertEqual(
            state.sessions["order-race"]?.recentMessages.map { ($0.isUser ? "U:" : "A:") + $0.text },
            ["U:U1", "A:A1", "U:U2", "A:A2"]
        )

        // 3. Late single `Assistant(A1)` delta whose JSONL timestamp predates Turn 2's
        // `turnStartedAt` slots between `[U1, U2]` as `[U1, A1, U2]`.
        let p1Late = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "order-ts",
            "_source": "claude",
            "prompt": "U1",
        ])
        let p2Late = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "order-ts",
            "_source": "claude",
            "prompt": "U2",
        ])
        state.handleEvent(try XCTUnwrap(HookEvent(from: p1Late)))
        state.handleEvent(try XCTUnwrap(HookEvent(from: p2Late)))
        let turn2Start = try XCTUnwrap(state.sessions["order-ts"]?.turnStartedAt)

        state.applyTranscriptDelta(ConversationTailDelta(
            sessionId: "order-ts",
            lastUserPrompt: nil,
            lastAssistantMessage: "A1",
            messages: [
                ConversationTailMessage(
                    isUser: false,
                    text: "A1",
                    timestamp: turn2Start.addingTimeInterval(-2.0)
                ),
            ]
        ))
        XCTAssertEqual(
            state.sessions["order-ts"]?.recentMessages.map { ($0.isUser ? "U:" : "A:") + $0.text },
            ["U:U1", "A:A1", "U:U2"]
        )
    }

    func testReadRecentTranscriptPreservesChronologicalWindowWithoutGroupingUsers() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-recent-order-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let path = dir.appendingPathComponent("session.jsonl").path
        var lines: [String] = []
        lines.append(#"{"type":"user","message":{"role":"user","content":"U1"}}"#)
        for i in 0..<(SessionSnapshot.conversationMessageLimit + 10) {
            lines.append(#"{"type":"assistant","message":{"role":"assistant","content":"A1_\#(i)"}}"#)
        }
        lines.append(#"{"type":"user","message":{"role":"user","content":"U2"}}"#)
        lines.append(#"{"type":"assistant","message":{"role":"assistant","content":"A2"}}"#)
        try (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)

        let (_, messages) = AppState.readRecentFromTranscript(path: path)
        XCTAssertEqual(messages.count, SessionSnapshot.conversationMessageLimit)
        XCTAssertFalse(messages.contains(where: { $0.matches(isUser: true, text: "U1") }))
        XCTAssertEqual(
            messages.suffix(2).map { ($0.isUser ? "U:" : "A:") + $0.text },
            ["U:U2", "A:A2"]
        )
        for idx in 1..<messages.count {
            XCTAssertFalse(
                messages[idx - 1].isUser && messages[idx].isUser,
                "Chronological window must not collapse separated user prompts next to each other"
            )
        }
    }

    func testNormalizedSupportedSourceAndCustomSourceCacheInvalidation() throws {
        let key = SessionSnapshot.customCLIConfigsKey
        let previous = UserDefaults.standard.data(forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        // Built-in sources and aliases resolve without custom config entries.
        XCTAssertEqual(SessionSnapshot.normalizedSupportedSource("claude-code"), "claude")
        XCTAssertEqual(SessionSnapshot.normalizedSupportedSource("agy"), "google-antigravity")
        XCTAssertNil(SessionSnapshot.normalizedSupportedSource("custom-agent-xyz"))

        // Adding a custom CLI config invalidates the cache via UserDefaults notification.
        let payload: [[String: Any]] = [[
            "source": "custom-agent-xyz",
            "name": "Custom Agent XYZ",
        ]]
        let data = try JSONSerialization.data(withJSONObject: payload)
        UserDefaults.standard.set(data, forKey: key)

        XCTAssertEqual(SessionSnapshot.normalizedSupportedSource("custom-agent-xyz"), "custom-agent-xyz")
        var snapshot = SessionSnapshot()
        snapshot.source = "custom-agent-xyz"
        XCTAssertEqual(snapshot.sourceLabel, "Custom Agent XYZ")

        // Removing the custom config invalidates the cache again.
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertNil(SessionSnapshot.normalizedSupportedSource("custom-agent-xyz"))

        // Bare interactive shells short-circuit cleanly without inheriting stale hooks,
        // while a shell invocation carrying an agent argument still resolves.
        XCTAssertNil(
            CLIProcessResolver.currentAgentResolution(
                activeHookSource: "claude",
                activeHookPID: 123,
                foregroundPID: 123,
                foregroundExecutablePath: "/bin/zsh"
            )
        )
        XCTAssertEqual(
            CLIProcessResolver.currentAgentResolution(
                activeHookSource: nil,
                activeHookPID: nil,
                foregroundPID: 456,
                foregroundExecutablePath: "/bin/sh",
                foregroundArguments: ["-c", "/usr/local/bin/claude"]
            )?.source,
            "claude"
        )
    }

    // MARK: - Conversation reset (/clear, /new, /reset) tracking

    @MainActor
    func testConversationResetCommandRecognitionAndSurfaceResetState() throws {
        XCTAssertTrue(AgentConversationResetCommand.isConversationResetCommand("/clear"))
        XCTAssertTrue(AgentConversationResetCommand.isConversationResetCommand("  /CLEAR  "))
        XCTAssertTrue(AgentConversationResetCommand.isConversationResetCommand("/new"))
        XCTAssertTrue(AgentConversationResetCommand.isConversationResetCommand("/reset"))
        XCTAssertFalse(AgentConversationResetCommand.isConversationResetCommand("/clear cache"))
        XCTAssertFalse(AgentConversationResetCommand.isConversationResetCommand("/compact"))
        XCTAssertFalse(AgentConversationResetCommand.isConversationResetCommand("clear"))

        let state = AppState()
        let surfaceID = "SURF-CLEAR-1"
        var local = SessionSnapshot(startTime: Date())
        local.source = "google-antigravity"
        local.status = .idle
        local.adeckSurfaceId = surfaceID
        local.transcriptPath = "/tmp/old/transcript_full.jsonl"
        local.lastUserPrompt = "old prompt"
        local.lastAssistantMessage = "old reply"
        state.sessions["old-local"] = local

        XCTAssertEqual(state.conversationResetGeneration(forSurfaceId: surfaceID), 0)
        XCTAssertFalse(state.isSurfaceConversationCleared(surfaceID))

        state.resetConversationOnSurface(surfaceID)

        XCTAssertNil(state.sessions["old-local"])
        XCTAssertEqual(state.conversationResetGeneration(forSurfaceId: surfaceID), 1)
        XCTAssertTrue(state.isSurfaceConversationCleared(surfaceID))

        // Remote SSH session retains its surface registration while wiping conversation fields.
        let remoteSurfaceID = "SURF-CLEAR-REMOTE"
        var remote = SessionSnapshot(startTime: Date())
        remote.source = "claude"
        remote.status = .running
        remote.adeckSurfaceId = remoteSurfaceID
        remote.remoteHostId = "host-1"
        remote.transcriptPath = "/remote/old.jsonl"
        remote.providerSessionId = "remote-old"
        remote.lastUserPrompt = "remote prompt"
        remote.lastAssistantMessage = "remote reply"
        state.sessions["remote-old"] = remote

        state.resetConversationOnSurface(remoteSurfaceID)

        let clearedRemote = try XCTUnwrap(state.sessions["remote-old"])
        XCTAssertEqual(clearedRemote.status, .idle)
        XCTAssertNil(clearedRemote.transcriptPath)
        XCTAssertNil(clearedRemote.providerSessionId)
        XCTAssertNil(clearedRemote.lastUserPrompt)
        XCTAssertNil(clearedRemote.lastAssistantMessage)
        XCTAssertTrue(clearedRemote.recentMessages.isEmpty)
        XCTAssertTrue(state.isSurfaceConversationCleared(remoteSurfaceID))
        XCTAssertEqual(state.conversationResetGeneration(forSurfaceId: remoteSurfaceID), 1)

        // Next real UserPromptSubmit on the surface clears the `clearedSurfaces` flag.
        let nextPrompt = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "new-local",
            "_source": "google-antigravity",
            "_adeck_surface_id": surfaceID,
            "cwd": "/tmp/repo",
            "prompt": "brand new conversation",
        ])
        state.handleEvent(try XCTUnwrap(HookEvent(from: nextPrompt)))
        XCTAssertFalse(state.isSurfaceConversationCleared(surfaceID))
        XCTAssertNotNil(state.sessions["new-local"])
    }

    @MainActor
    func testNativePendingQuestionResolutionSupportsOpenCodePrefixAndMultiSelectLabels() async throws {
        XCTAssertTrue(HookEvent.isQuestionToolName("AskQuestion"))
        XCTAssertTrue(HookEvent.isQuestionToolName("question"))
        XCTAssertTrue(HookEvent.isQuestionToolName("ask_question"))
        XCTAssertTrue(HookEvent.isQuestionToolName("AskUserQuestion"))
        XCTAssertTrue(HookEvent.isQuestionToolName("request_user_input"))
        XCTAssertTrue(HookEvent.isQuestionToolName("ask_user"))
        XCTAssertFalse(HookEvent.isQuestionToolName("Bash"))

        let state = AppState()
        let eventData = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PermissionRequest",
            "session_id": "opencode-sess-42",
            "_source": "opencode",
            "tool_name": "AskUserQuestion",
            "tool_input": [
                "questions": [
                    [
                        "header": "Targets",
                        "question": "Select build targets",
                        "multiSelect": true,
                        "options": [
                            ["label": "Debug", "description": "Fast"],
                            ["label": "Release", "description": "Optimized"],
                        ],
                    ]
                ]
            ],
        ])
        let hookEvent = try XCTUnwrap(HookEvent(from: eventData))

        let responseData: Data = await withCheckedContinuation { continuation in
            state.handleAskUserQuestion(hookEvent, continuation: continuation)
            let resolved = state.answerPendingQuestionForSession(
                candidateSessionIDs: ["sess-42"],
                answers: [
                    ChannelTerminalQuestionAnswer(
                        optionIndices: [0, 1],
                        selectedLabels: ["Debug", "Release"],
                        customText: nil,
                        isMultiSelect: true,
                        optionCount: 2
                    )
                ]
            )
            XCTAssertTrue(resolved)
        }

        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: responseData) as? [String: Any])
        let hookOut = try XCTUnwrap(json["hookSpecificOutput"] as? [String: Any])
        let decision = try XCTUnwrap(hookOut["decision"] as? [String: Any])
        let updatedInput = try XCTUnwrap(decision["updatedInput"] as? [String: Any])
        let answerLists = try XCTUnwrap(updatedInput["answerLists"] as? [[String]])
        XCTAssertEqual(answerLists, [["Debug", "Release"]])
    }
}
