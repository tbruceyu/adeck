import XCTest
@testable import AdeckCore

final class AgentLifecycleTests: XCTestCase {

    // MARK: - Helpers

    func testClaudeProjectDirectoryEncodingReplacesPunctuation() {
        XCTAssertEqual(
            AgentProjectPathEncoding.claudeProjectDirectory("/Users/jane.doe/sample_app/"),
            "-Users-jane-doe-sample-app"
        )
    }

    private func hookEvent(
        name: String,
        sessionId: String = "sess-1",
        source: String? = "claude",
        extra: [String: Any] = [:]
    ) -> HookEvent {
        var json: [String: Any] = [
            "hook_event_name": name,
            "session_id": sessionId,
        ]
        if let source {
            json["_source"] = source
        }
        for (k, v) in extra { json[k] = v }
        let data = try! JSONSerialization.data(withJSONObject: json)
        return HookEvent(from: data)!
    }

    // MARK: - Agent Status ordering

    func testAgentStatusDisplaySortKeyPrioritizesUnseenCompletionThenActiveThenSeenIdle() {
        let older = Date(timeIntervalSince1970: 100)
        let newer = Date(timeIntervalSince1970: 200)
        let viewed = Date(timeIntervalSince1970: 300)
        let keys = [
            "seen-idle": AgentStatusDisplaySortKey(
                sessionId: "seen-idle",
                status: .idle,
                promptSubmittedAt: newer,
                turnEndedAt: newer,
                lastViewedTurnEndedAt: viewed
            ),
            "active": AgentStatusDisplaySortKey(
                sessionId: "active",
                status: .processing,
                promptSubmittedAt: newer,
                turnEndedAt: nil,
                lastViewedTurnEndedAt: nil
            ),
            "new-unseen": AgentStatusDisplaySortKey(
                sessionId: "new-unseen",
                status: .idle,
                promptSubmittedAt: newer,
                turnEndedAt: newer,
                lastViewedTurnEndedAt: nil
            ),
            "old-unseen": AgentStatusDisplaySortKey(
                sessionId: "old-unseen",
                status: .idle,
                promptSubmittedAt: older,
                turnEndedAt: older,
                lastViewedTurnEndedAt: nil
            ),
        ]

        XCTAssertEqual(
            keys.sorted { $0.value < $1.value }.map { $0.key },
            ["old-unseen", "new-unseen", "active", "seen-idle"]
        )
    }

    func testAgentStatusDisplaySortKeyOrdersAscendingByPromptTimeWithinEachBucket() {
        let earliest = Date(timeIntervalSince1970: 100)
        let middle = Date(timeIntervalSince1970: 200)
        let latest = Date(timeIntervalSince1970: 300)

        let activeKeys = [
            "latest": AgentStatusDisplaySortKey(
                sessionId: "latest",
                status: .waitingApproval,
                promptSubmittedAt: latest,
                turnEndedAt: nil,
                lastViewedTurnEndedAt: nil
            ),
            "earliest": AgentStatusDisplaySortKey(
                sessionId: "earliest",
                status: .running,
                promptSubmittedAt: earliest,
                turnEndedAt: nil,
                lastViewedTurnEndedAt: nil
            ),
            "middle": AgentStatusDisplaySortKey(
                sessionId: "middle",
                status: .processing,
                promptSubmittedAt: middle,
                turnEndedAt: nil,
                lastViewedTurnEndedAt: nil
            ),
        ]
        XCTAssertEqual(
            activeKeys.sorted { $0.value < $1.value }.map(\.key),
            ["earliest", "middle", "latest"]
        )

        // Identical prompt timestamps fall back deterministically to sessionId.
        let tieA = AgentStatusDisplaySortKey(
            sessionId: "sess-a",
            status: .running,
            promptSubmittedAt: earliest,
            turnEndedAt: nil,
            lastViewedTurnEndedAt: nil
        )
        let tieB = AgentStatusDisplaySortKey(
            sessionId: "sess-b",
            status: .running,
            promptSubmittedAt: earliest,
            turnEndedAt: nil,
            lastViewedTurnEndedAt: nil
        )
        XCTAssertTrue(tieA < tieB)
    }

    func testReduceEventPromptOrderTimestampStaysStableAcrossToolEventsAndStop() {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "UserPromptSubmit", sessionId: "sess-1", extra: ["prompt": "First prompt"]),
            maxHistory: 20
        )
        guard let promptTime = sessions["sess-1"]?.lastUserPromptAt else {
            return XCTFail("UserPromptSubmit should record lastUserPromptAt")
        }
        XCTAssertEqual(sessions["sess-1"]?.promptOrderTimestamp, promptTime)

        // Subsequent tool calls and assistant activity must never shift promptOrderTimestamp.
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "PreToolUse", sessionId: "sess-1", extra: ["tool_name": "Bash"]),
            maxHistory: 20
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "PostToolUse", sessionId: "sess-1", extra: ["tool_name": "Bash"]),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.lastUserPromptAt, promptTime)
        XCTAssertEqual(sessions["sess-1"]?.promptOrderTimestamp, promptTime)

        // Internal envelope prompts and mid-turn repeated Antigravity PreInvocation must not shift it.
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "UserPromptSubmit",
                sessionId: "sess-1",
                extra: ["prompt": "<task-notification>done</task-notification>"]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.lastUserPromptAt, promptTime)

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "UserPromptSubmit",
                sessionId: "sess-1",
                extra: ["prompt": "First prompt", "_adeck_from_pre_invocation": true]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.lastUserPromptAt, promptTime)

        // Completing the turn preserves lastUserPromptAt even after turnStartedAt clears.
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "Stop", sessionId: "sess-1", extra: ["last_assistant_message": "All done"]),
            maxHistory: 20
        )
        XCTAssertNil(sessions["sess-1"]?.turnStartedAt)
        XCTAssertEqual(sessions["sess-1"]?.lastUserPromptAt, promptTime)
        XCTAssertEqual(sessions["sess-1"]?.promptOrderTimestamp, promptTime)
    }

    // MARK: - Agent count summary

    func testSessionSummaryMatchesDisplayedSessionsEvenWhenSharingSurfaceId() {
        var first = SessionSnapshot()
        first.status = .processing
        first.adeckSurfaceId = "surface-a"

        var second = SessionSnapshot()
        second.status = .running
        second.adeckSurfaceId = "surface-a"

        let summary = deriveSessionSummary(from: [
            "first": first,
            "second": second,
        ])

        XCTAssertEqual(summary.activeSessionCount, 2)
        XCTAssertEqual(summary.totalSessionCount, 2)
    }

    func testSessionSummaryKeepsDistinctAdeckSurfacesSeparate() {
        var first = SessionSnapshot()
        first.status = .processing
        first.adeckSurfaceId = "surface-a"

        var second = SessionSnapshot()
        second.status = .idle
        second.adeckSurfaceId = "surface-b"

        let summary = deriveSessionSummary(from: [
            "first": first,
            "second": second,
        ])

        XCTAssertEqual(summary.activeSessionCount, 1)
        XCTAssertEqual(summary.totalSessionCount, 2)
    }

    func testSessionSummaryCountsUnboundSessionsIndividually() {
        var local = SessionSnapshot()
        local.status = .processing

        var remote = SessionSnapshot()
        remote.status = .idle
        remote.remoteHostId = "remote-a"

        let summary = deriveSessionSummary(from: [
            "local": local,
            "remote": remote,
        ])

        XCTAssertEqual(summary.activeSessionCount, 1)
        XCTAssertEqual(summary.totalSessionCount, 2)
    }

    func testSessionSummaryCountsActiveAndIdleSessionsOnSameSurfaceIndividually() {
        var idle = SessionSnapshot()
        idle.status = .idle
        idle.adeckSurfaceId = "surface-a"

        var active = SessionSnapshot()
        active.status = .waitingApproval
        active.adeckSurfaceId = "surface-a"

        let summary = deriveSessionSummary(from: [
            "idle": idle,
            "active": active,
        ])

        XCTAssertEqual(summary.status, .waitingApproval)
        XCTAssertEqual(summary.activeSessionCount, 1)
        XCTAssertEqual(summary.totalSessionCount, 2)
    }

    // MARK: - reduceEvent latch

    func testUserPromptSubmitSetsProcessing() {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "UserPromptSubmit", extra: ["prompt": "hi"]),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .processing)
        XCTAssertNil(sessions["sess-1"]?.turnEndedAt)
    }

    func testUserPromptSubmitDoesNotReplacePromptWithInternalEnvelope() {
        var sessions: [String: SessionSnapshot] = ["sess-1": SessionSnapshot()]
        sessions["sess-1"]?.lastUserPrompt = "发布画布自适应"
        sessions["sess-1"]?.addRecentMessage(ChatMessage(isUser: true, text: "发布画布自适应"))

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "UserPromptSubmit",
                extra: ["prompt": "<task-notification>\n<status>completed</status>\n</task-notification>"]
            ),
            maxHistory: 20
        )

        XCTAssertEqual(sessions["sess-1"]?.status, .processing)
        XCTAssertEqual(sessions["sess-1"]?.lastUserPrompt, "发布画布自适应")
        XCTAssertEqual(sessions["sess-1"]?.recentMessages.last?.text, "发布画布自适应")
    }

    func testUserPromptSubmitPreservesExplicitHumanInternalEnvelopeQuote() {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "UserPromptSubmit",
                extra: [
                    "origin": ["kind": "human"],
                    "promptSource": "typed",
                    "turnOrigin": "human",
                    "prompt": "<task-notification>example for debugging</task-notification>",
                ]
            ),
            maxHistory: 20
        )

        XCTAssertEqual(sessions["sess-1"]?.lastUserPrompt, "<task-notification>example for debugging</task-notification>")
        XCTAssertEqual(sessions["sess-1"]?.recentMessages.last?.text, "<task-notification>example for debugging</task-notification>")
    }

    func testStopSetsIdleAndLatch() {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "UserPromptSubmit", extra: ["prompt": "hi"]),
            maxHistory: 20
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "Stop"),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .idle)
        XCTAssertNotNil(sessions["sess-1"]?.turnEndedAt)
        XCTAssertTrue(sessions["sess-1"]?.awaitingNextPrompt == true)
    }

    func testStopDefersCompletionWhileSubagentIsActive() {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "SubagentStart",
                extra: ["agent_id": "child-1", "agent_type": "Explore"]
            ),
            maxHistory: 20
        )

        let stopEffects = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "Stop"),
            maxHistory: 20
        )

        XCTAssertEqual(sessions["sess-1"]?.status, .running)
        XCTAssertEqual(sessions["sess-1"]?.currentTool, "Agent")
        XCTAssertTrue(sessions["sess-1"]?.completionDeferredForSubagents == true)
        XCTAssertNil(sessions["sess-1"]?.turnEndedAt)
        XCTAssertFalse(stopEffects.contains(.enqueueCompletion(sessionId: "sess-1")))

        let childStopEffects = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "SubagentStop", extra: ["agent_id": "child-1"]),
            maxHistory: 20
        )

        XCTAssertEqual(sessions["sess-1"]?.status, .idle)
        XCTAssertFalse(sessions["sess-1"]?.completionDeferredForSubagents == true)
        XCTAssertNotNil(sessions["sess-1"]?.turnEndedAt)
        XCTAssertTrue(childStopEffects.contains(.enqueueCompletion(sessionId: "sess-1")))
    }

    func testLateSubagentStartRetractsCompletionUntilChildStops() {
        var sessions: [String: SessionSnapshot] = [:]
        let parentStopEffects = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "Stop"),
            maxHistory: 20
        )
        XCTAssertTrue(parentStopEffects.contains(.enqueueCompletion(sessionId: "sess-1")))

        let childStartEffects = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "SubagentStart",
                extra: ["agent_id": "child-1", "agent_type": "Explore"]
            ),
            maxHistory: 20
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "PreToolUse",
                extra: ["agent_id": "child-1", "tool_name": "Read"]
            ),
            maxHistory: 20
        )

        XCTAssertEqual(sessions["sess-1"]?.status, .running)
        XCTAssertEqual(sessions["sess-1"]?.subagents["child-1"]?.currentTool, "Read")
        XCTAssertNil(sessions["sess-1"]?.turnEndedAt)
        XCTAssertTrue(sessions["sess-1"]?.completionDeferredForSubagents == true)
        XCTAssertTrue(childStartEffects.contains(.cancelCompletion(sessionId: "sess-1")))

        let childStopEffects = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "SubagentStop", extra: ["agent_id": "child-1"]),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .idle)
        XCTAssertNil(sessions["sess-1"]?.subagents["child-1"])
        XCTAssertNotNil(sessions["sess-1"]?.turnEndedAt)
        XCTAssertFalse(sessions["sess-1"]?.completionDeferredForSubagents == true)
        XCTAssertTrue(childStopEffects.contains(.enqueueCompletion(sessionId: "sess-1")))
    }

    func testLatchedTurnIgnoresPostStopPreToolUse() {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "UserPromptSubmit", extra: ["prompt": "hi"]),
            maxHistory: 20
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "Stop"),
            maxHistory: 20
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "PreToolUse", extra: ["tool_name": "Bash"]),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .idle)
        XCTAssertNil(sessions["sess-1"]?.currentTool)
        XCTAssertNotNil(sessions["sess-1"]?.turnEndedAt)
    }

    func testNextUserPromptClearsLatch() {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "Stop"),
            maxHistory: 20
        )
        XCTAssertNotNil(sessions["sess-1"]?.turnEndedAt)
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "UserPromptSubmit", extra: ["prompt": "again"]),
            maxHistory: 20
        )
        XCTAssertNil(sessions["sess-1"]?.turnEndedAt)
        XCTAssertEqual(sessions["sess-1"]?.status, .processing)
    }

    // MARK: - Disk revive policy

    func testClaudeDoesNotReviveFromDiskAfterStop() {
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldReviveFromDiskActivity(
                source: "claude",
                status: .idle,
                turnEnded: true,
                hasProcessMonitor: true,
                diskActivityAge: 1
            )
        )
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldReviveFromDiskActivity(
                source: "claude",
                status: .idle,
                turnEnded: false,
                hasProcessMonitor: true,
                diskActivityAge: 1
            )
        )
        XCTAssertFalse(
            AgentLifecyclePolicy.policy(for: "claude").allowDiskRevive
        )
    }

    func testTraecliRevivesFromDiskWhenRolloutGrows() {
        XCTAssertTrue(AgentLifecyclePolicy.policy(for: "traecli").allowDiskRevive)
        XCTAssertTrue(
            AgentLifecyclePolicy.shouldReviveFromDiskActivity(
                source: "traecli",
                status: .idle,
                turnEnded: false,
                hasProcessMonitor: true,
                diskActivityAge: 5
            )
        )
        // Explicit Stop latch still blocks revive until next prompt.
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldReviveFromDiskActivity(
                source: "traecli",
                status: .idle,
                turnEnded: true,
                hasProcessMonitor: true,
                diskActivityAge: 5
            )
        )
    }

    func testTraecliNewRolloutTurnClearsOlderStopLatch() {
        let stoppedAt = Date(timeIntervalSince1970: 100)
        let started = TranscriptTurnEvent(
            kind: .started,
            timestamp: Date(timeIntervalSince1970: 200)
        )

        XCTAssertTrue(AgentLifecyclePolicy.shouldStartTurnFromTranscript(
            source: "traecli",
            status: .idle,
            turnEndedAt: stoppedAt,
            hasProcessMonitor: true,
            latestTurnEvent: started
        ))
        XCTAssertFalse(AgentLifecyclePolicy.shouldStartTurnFromTranscript(
            source: "traecli",
            status: .idle,
            turnEndedAt: Date(timeIntervalSince1970: 300),
            hasProcessMonitor: true,
            latestTurnEvent: started
        ))
        XCTAssertFalse(AgentLifecyclePolicy.shouldStartTurnFromTranscript(
            source: "claude",
            status: .idle,
            turnEndedAt: stoppedAt,
            hasProcessMonitor: true,
            latestTurnEvent: started
        ))
        XCTAssertFalse(AgentLifecyclePolicy.shouldStartTurnFromTranscript(
            source: "traecli",
            status: .idle,
            turnEndedAt: stoppedAt,
            hasProcessMonitor: false,
            latestTurnEvent: started
        ))
    }

    func testJSONLTailerIgnoresInternalClaudeRequestContext() {
        let data = Data("""
        {"type":"user","isSidechain":false,"origin":{"kind":"human"},"promptSource":"typed","turnOrigin":"human","message":{"role":"user","content":"你好"}}
        {"type":"attachment","renderedRole":"system","message":{"role":"user","content":"project context"}}
        {"type":"user","isMeta":true,"message":{"role":"user","content":"internal metadata"}}
        {"type":"user","isSidechain":true,"message":{"role":"user","content":"subagent prompt"}}
        {"type":"api-request-blob","message":{"role":"user","content":[{"type":"text","text":"<system-reminder>private context</system-reminder>"},{"type":"text","text":"你好"}]}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"你好！有什么我可以帮你的吗？"}]}}

        """.utf8)

        let result = JSONLTailer.scanLines(data)

        XCTAssertEqual(result.delta.lastUserPrompt, "你好")
        XCTAssertEqual(result.delta.lastAssistantMessage, "你好！有什么我可以帮你的吗？")
    }

    func testVisibleMessageRejectsNonHumanProvenance() {
        let json: [String: Any] = [
            "type": "user",
            "origin": ["kind": "internal"],
            "message": ["role": "user", "content": "hidden"],
        ]

        XCTAssertNil(JSONLTailer.visibleMessage(from: json))
    }

    func testVisibleMessageRejectsLegacyInternalUserEnvelopes() {
        for text in [
            "<task-notification>\n<status>completed</status>\n</task-notification>",
            "  \n<system-reminder>private context</system-reminder>",
        ] {
            XCTAssertNil(JSONLTailer.visibleMessage(from: [
                "type": "user",
                "message": ["role": "user", "content": text],
            ]))
        }
    }

    func testVisibleMessageAllowsExplicitHumanToQuoteInternalEnvelope() throws {
        let visible = try XCTUnwrap(JSONLTailer.visibleMessage(from: [
            "type": "user",
            "origin": ["kind": "human"],
            "promptSource": "typed",
            "turnOrigin": "human",
            "message": [
                "role": "user",
                "content": "<task-notification>example for debugging</task-notification>",
            ],
        ]))

        XCTAssertEqual(visible.role, .user)
        XCTAssertEqual(visible.text, "<task-notification>example for debugging</task-notification>")
    }

    func testVisibleMessageAllowsQueuedAndSuggestionAcceptedHumanPrompts() throws {
        for source in ["queued", "suggestion_accepted"] {
            let visible = try XCTUnwrap(JSONLTailer.visibleMessage(from: [
                "type": "user",
                "origin": ["kind": "human"],
                "promptSource": source,
                "turnOrigin": "human",
                "message": [
                    "role": "user",
                    "content": "这个叫拔萝卜",
                ],
            ]))

            XCTAssertEqual(visible.role, .user)
            XCTAssertEqual(visible.text, "这个叫拔萝卜")
        }

        // Non-human prompt sources remain filtered out even if present on user rows.
        for source in ["system", "sdk"] {
            XCTAssertNil(JSONLTailer.visibleMessage(from: [
                "type": "user",
                "promptSource": source,
                "turnOrigin": source,
                "message": [
                    "role": "user",
                    "content": "automated prompt",
                ],
            ]))
        }
    }

    func testUserPromptSubmitAllowsQueuedFollowUpPrompt() {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "UserPromptSubmit",
                extra: [
                    "origin": ["kind": "human"],
                    "promptSource": "queued",
                    "turnOrigin": "human",
                    "prompt": "这个叫拔萝卜",
                ]
            ),
            maxHistory: 20
        )

        XCTAssertEqual(sessions["sess-1"]?.lastUserPrompt, "这个叫拔萝卜")
        XCTAssertEqual(sessions["sess-1"]?.recentMessages.last?.text, "这个叫拔萝卜")
    }

    func testVisibleMessageRejectsToolAndRenderedSystemRows() {
        XCTAssertNil(JSONLTailer.visibleMessage(from: [
            "type": "user",
            "toolUseResult": ["status": "completed"],
            "message": ["role": "user", "content": "tool output"],
        ]))
        XCTAssertNil(JSONLTailer.visibleMessage(from: [
            "type": "user",
            "renderedRole": "system",
            "message": ["role": "user", "content": "system context"],
        ]))
    }

    func testJSONLTailerSurfacesLatestRolloutTurnLifecycle() {
        let data = Data("""
        {"timestamp":"2026-09-06T09:32:53.732Z","type":"event_msg","payload":{"type":"task_complete"}}
        {"timestamp":"2026-09-06T09:35:49.818Z","type":"event_msg","payload":{"type":"task_started"}}

        """.utf8)

        let result = JSONLTailer.scanLines(data)
        XCTAssertEqual(result.delta.latestTurnEvent?.kind, .started)
        let timestamp = try! XCTUnwrap(result.delta.latestTurnEvent?.timestamp)
        XCTAssertEqual(
            timestamp.timeIntervalSince1970,
            1_788_687_349.818,
            accuracy: 0.001
        )
        XCTAssertFalse(result.delta.isEmpty)
    }

    func testLatestRolloutTurnEventFindsStartBeforeLargeOutputTail() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("jsonl")
        defer { try? FileManager.default.removeItem(at: url) }

        var text = """
        {"timestamp":"2026-09-06T09:32:53.732Z","type":"event_msg","payload":{"type":"task_complete"}}
        {"timestamp":"2026-09-06T09:35:49.818Z","type":"event_msg","payload":{"type":"task_started"}}

        """
        text += String(repeating: "{\"type\":\"history_mutation\"}\n", count: 20_000)
        try text.write(to: url, atomically: true, encoding: .utf8)

        let event = try XCTUnwrap(TurnCompletion.codexRolloutLatestTurnEvent(atPath: url.path))
        XCTAssertEqual(event.kind, .started)
    }

    func testLifecyclePoliciesIdentifyReliableCompletionSources() {
        let sources = [
            "claude", "cursor", "cursor-cli", "trae", "gemini", "opencode",
            "copilot", "qoder", "qoder-cli", "kimi", "kiro", "pi", "hermes", "cline",
        ]
        for source in sources {
            XCTAssertTrue(AgentLifecyclePolicy.policy(for: source).reliableStopHook, source)
            XCTAssertFalse(
                AgentLifecyclePolicy.shouldIdleUnmonitoredSession(
                    source: source,
                    status: .processing,
                    hasCurrentTool: false,
                    elapsed: 3_600
                ),
                source
            )
        }

        XCTAssertFalse(AgentLifecyclePolicy.policy(for: "codex").reliableStopHook)
        XCTAssertEqual(AgentLifecyclePolicy.policy(for: "codex").transcriptCompletionSettleTime, 3)
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldIdleUnmonitoredSession(
                source: "codex", status: .processing, hasCurrentTool: false, elapsed: 299
            )
        )
        XCTAssertTrue(
            AgentLifecyclePolicy.shouldIdleUnmonitoredSession(
                source: "codex", status: .processing, hasCurrentTool: false, elapsed: 301
            )
        )
    }

    func testCursorCliExpectsLocalProcessButDesktopCursorDoesNot() {
        XCTAssertTrue(AgentLifecyclePolicy.expectsLocalProcess(source: "cursor-cli"))
        XCTAssertTrue(AgentLifecyclePolicy.expectsLocalProcess(source: "cursor-agent"))
        XCTAssertTrue(AgentLifecyclePolicy.expectsLocalProcess(source: "claude"))
        XCTAssertTrue(AgentLifecyclePolicy.expectsLocalProcess(source: "qoder-cli"))
        XCTAssertFalse(AgentLifecyclePolicy.expectsLocalProcess(source: "cursor"))
        XCTAssertFalse(AgentLifecyclePolicy.expectsLocalProcess(source: "trae"))
        XCTAssertFalse(AgentLifecyclePolicy.expectsLocalProcess(source: "qoder"))
        XCTAssertFalse(AgentLifecyclePolicy.expectsLocalProcess(source: "cline"))
    }

    func testPersistedTerminalSessionRequiresVerifiedLiveProcess() {
        XCTAssertTrue(AgentLifecyclePolicy.shouldRestorePersistedTerminalSession(
            hasVerifiedLiveProcess: true
        ))
        XCTAssertFalse(AgentLifecyclePolicy.shouldRestorePersistedTerminalSession(
            hasVerifiedLiveProcess: false
        ))
    }

    func testCursorCliIdlesWhenLocalProcessIsGone() {
        XCTAssertTrue(
            AgentLifecyclePolicy.shouldIdleMissingLocalProcess(
                source: "cursor-cli",
                status: .processing,
                isRemote: false,
                isNativeAppMode: false,
                hasLiveProcess: false,
                elapsed: 31
            )
        )
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldIdleMissingLocalProcess(
                source: "cursor-cli",
                status: .processing,
                isRemote: false,
                isNativeAppMode: false,
                hasLiveProcess: false,
                elapsed: 10
            )
        )
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldIdleMissingLocalProcess(
                source: "cursor-cli",
                status: .processing,
                isRemote: false,
                isNativeAppMode: false,
                hasLiveProcess: true,
                elapsed: 120
            )
        )
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldIdleMissingLocalProcess(
                source: "cursor",
                status: .processing,
                isRemote: false,
                isNativeAppMode: false,
                hasLiveProcess: false,
                elapsed: 120
            )
        )
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldIdleMissingLocalProcess(
                source: "cline",
                status: .processing,
                isRemote: false,
                isNativeAppMode: false,
                hasLiveProcess: false,
                elapsed: 120
            )
        )
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldIdleMissingLocalProcess(
                source: "cursor-cli",
                status: .processing,
                isRemote: true,
                isNativeAppMode: false,
                hasLiveProcess: false,
                elapsed: 120
            )
        )
    }

    func testStructuredTranscriptCompletionIdlesActiveSession() {
        XCTAssertTrue(
            AgentLifecyclePolicy.shouldIdleFinishedTranscript(
                source: "cursor-cli",
                status: .processing,
                elapsed: 3,
                transcriptSaysTurnFinished: true
            )
        )
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldIdleFinishedTranscript(
                source: "cursor-cli",
                status: .processing,
                elapsed: 1,
                transcriptSaysTurnFinished: true
            )
        )
        // A terminal transcript marker is authoritative even if an interrupted
        // tool left stale running/current-tool state behind.
        XCTAssertTrue(
            AgentLifecyclePolicy.shouldIdleFinishedTranscript(
                source: "traecli",
                status: .running,
                elapsed: 10,
                transcriptSaysTurnFinished: true
            )
        )
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldIdleFinishedTranscript(
                source: "cursor-cli",
                status: .processing,
                elapsed: 10,
                transcriptSaysTurnFinished: false
            )
        )
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldIdleFinishedTranscript(
                source: "gemini",
                status: .processing,
                elapsed: 10,
                transcriptSaysTurnFinished: true
            )
        )
    }

    // MARK: - TraeCli internal session routing

    func testTraeCliInternalSessionRoutesToActiveSameProcessAndSurface() {
        var parent = SessionSnapshot(startTime: Date(timeIntervalSince1970: 10))
        parent.source = "traecli"
        parent.status = .processing
        parent.cliPid = 123
        parent.adeckSurfaceId = "surface-a"
        parent.lastActivity = Date(timeIntervalSince1970: 20)

        let parentId = InternalSessionRouting.traeCliCanonicalSessionId(
            source: "traecli",
            incomingSessionId: "memory-thread",
            cliPid: 123,
            surfaceId: "surface-a",
            sessions: ["main-thread": parent]
        )

        XCTAssertEqual(parentId, "main-thread")
    }

    func testTraeCliInternalSessionDoesNotCrossProcessOrSurface() {
        var parent = SessionSnapshot()
        parent.source = "traecli"
        parent.status = .processing
        parent.cliPid = 123
        parent.adeckSurfaceId = "surface-a"
        let sessions = ["main-thread": parent]

        XCTAssertNil(InternalSessionRouting.traeCliCanonicalSessionId(
            source: "traecli",
            incomingSessionId: "child",
            cliPid: 456,
            surfaceId: "surface-a",
            sessions: sessions
        ))
        XCTAssertNil(InternalSessionRouting.traeCliCanonicalSessionId(
            source: "traecli",
            incomingSessionId: "child",
            cliPid: 123,
            surfaceId: "surface-b",
            sessions: sessions
        ))
    }

    func testTraeCliNewThreadUsesExistingInstanceCard() {
        var parent = SessionSnapshot()
        parent.source = "traecli"
        parent.status = .idle
        parent.cliPid = 123
        parent.adeckSurfaceId = "surface-a"
        let sessions = ["old-thread": parent]

        XCTAssertEqual(
            InternalSessionRouting.traeCliCanonicalSessionId(
                source: "traecli",
                incomingSessionId: "new-thread",
                cliPid: 123,
                surfaceId: "surface-a",
                sessions: sessions
            ),
            "old-thread"
        )
    }

    func testTraeCliNewThreadDoesNotUseAnotherInstance() {
        var otherProcess = SessionSnapshot()
        otherProcess.source = "traecli"
        otherProcess.status = .idle
        otherProcess.cliPid = 456
        otherProcess.adeckSurfaceId = "surface-a"

        var otherSurface = SessionSnapshot()
        otherSurface.source = "traecli"
        otherSurface.status = .idle
        otherSurface.cliPid = 123
        otherSurface.adeckSurfaceId = "surface-b"

        XCTAssertNil(InternalSessionRouting.traeCliCanonicalSessionId(
            source: "traecli",
            incomingSessionId: "new-thread",
            cliPid: 123,
            surfaceId: "surface-a",
            sessions: [
                "other-process": otherProcess,
                "other-surface": otherSurface,
            ]
        ))
    }

    func testTraeCliDuplicateCardsReconcileToOldestSession() {
        var main = SessionSnapshot(startTime: Date(timeIntervalSince1970: 10))
        main.source = "traecli"
        main.status = .processing
        main.cliPid = 123
        main.adeckSurfaceId = "surface-a"

        var memory = SessionSnapshot(startTime: Date(timeIntervalSince1970: 20))
        memory.source = "traecli"
        memory.status = .idle
        memory.cliPid = 123
        memory.adeckSurfaceId = "surface-a"

        let sessions = [
            "main-thread": main,
            "memory-thread": memory,
        ]
        XCTAssertEqual(InternalSessionRouting.traeCliCanonicalSessionId(
            source: "traecli",
            incomingSessionId: "memory-thread",
            cliPid: 123,
            surfaceId: "surface-a",
            sessions: sessions
        ), "main-thread")
        XCTAssertEqual(InternalSessionRouting.traeCliDuplicateSessionIds(
            source: "traecli",
            incomingSessionId: "main-thread",
            cliPid: 123,
            surfaceId: "surface-a",
            sessions: sessions
        ), ["memory-thread"])
    }

    func testTraeCliInternalSessionCompletionKeepsOneTopLevelSession() {
        var parent = SessionSnapshot()
        parent.source = "traecli"
        parent.status = .processing
        parent.cliPid = 123
        parent.adeckSurfaceId = "surface-a"
        var sessions = ["main-thread": parent]

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "SessionStart",
                sessionId: "main-thread",
                source: "traecli",
                extra: [
                    "agent_id": "memory-thread",
                    "agent_type": "Memory Writing",
                ]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions.count, 1)
        XCTAssertNotNil(sessions["main-thread"]?.subagents["memory-thread"])

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "SessionEnd",
                sessionId: "main-thread",
                source: "traecli",
                extra: ["agent_id": "memory-thread"]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions.count, 1)
        XCTAssertNil(sessions["main-thread"]?.subagents["memory-thread"])
    }

    // MARK: - Cursor Task child routing

    func testCursorChildFoldsIntoActiveParentOnSameSurface() {
        var parent = SessionSnapshot(startTime: Date(timeIntervalSince1970: 10))
        parent.source = "cursor"
        parent.status = .processing
        parent.adeckSurfaceId = "surface-a"
        parent.lastActivity = Date(timeIntervalSince1970: 20)

        let parentId = InternalSessionRouting.cursorChildParentSessionId(
            source: "cursor",
            incomingSessionId: "child-task",
            surfaceId: "surface-a",
            incomingStartTime: Date(timeIntervalSince1970: 30),
            sessions: ["parent-chat": parent],
            now: Date(timeIntervalSince1970: 40)
        )

        XCTAssertEqual(parentId, "parent-chat")
    }

    func testCursorChildDoesNotFoldWhenParentIsStaleAndStartIsMuchLater() {
        var parent = SessionSnapshot(startTime: Date(timeIntervalSince1970: 10))
        parent.source = "cursor"
        parent.status = .idle
        parent.adeckSurfaceId = "surface-a"
        parent.lastActivity = Date(timeIntervalSince1970: 20)

        XCTAssertNil(InternalSessionRouting.cursorChildParentSessionId(
            source: "cursor",
            incomingSessionId: "later-chat",
            surfaceId: "surface-a",
            incomingStartTime: Date(timeIntervalSince1970: 20 + 27 * 60),
            sessions: ["parent-chat": parent],
            now: Date(timeIntervalSince1970: 20 + 27 * 60)
        ))
    }

    func testCursorOlderSessionDoesNotFoldIntoNewerChild() {
        var child = SessionSnapshot(startTime: Date(timeIntervalSince1970: 80))
        child.source = "cursor"
        child.status = .processing
        child.adeckSurfaceId = "surface-a"

        XCTAssertNil(InternalSessionRouting.cursorChildParentSessionId(
            source: "cursor",
            incomingSessionId: "parent-chat",
            surfaceId: "surface-a",
            incomingStartTime: Date(timeIntervalSince1970: 10),
            sessions: ["child-task": child],
            now: Date(timeIntervalSince1970: 90)
        ))
    }

    func testCursorChildDoesNotFoldAcrossSurfacesOrNonCursorSources() {
        var cursorParent = SessionSnapshot()
        cursorParent.source = "cursor"
        cursorParent.status = .processing
        cursorParent.adeckSurfaceId = "surface-a"

        var claude = SessionSnapshot()
        claude.source = "claude"
        claude.status = .processing
        claude.adeckSurfaceId = "surface-a"

        XCTAssertNil(InternalSessionRouting.cursorChildParentSessionId(
            source: "cursor",
            incomingSessionId: "child",
            surfaceId: "surface-b",
            sessions: ["parent-chat": cursorParent]
        ))
        XCTAssertNil(InternalSessionRouting.cursorChildParentSessionId(
            source: "claude",
            incomingSessionId: "child",
            surfaceId: "surface-a",
            sessions: ["parent-chat": cursorParent]
        ))
        XCTAssertNil(InternalSessionRouting.cursorChildParentSessionId(
            source: "cursor",
            incomingSessionId: "child",
            surfaceId: "surface-a",
            sessions: ["claude-chat": claude]
        ))
    }

    func testCursorChildFoldsWhenIdleParentStartedInSameBurst() {
        var parent = SessionSnapshot(startTime: Date(timeIntervalSince1970: 10))
        parent.source = "cursor-cli"
        parent.status = .idle
        parent.adeckSurfaceId = "surface-a"
        parent.lastActivity = Date(timeIntervalSince1970: 10)

        XCTAssertEqual(
            InternalSessionRouting.cursorChildParentSessionId(
                source: "cursor",
                incomingSessionId: "child-task",
                surfaceId: "surface-a",
                incomingStartTime: Date(timeIntervalSince1970: 70),
                sessions: ["parent-chat": parent],
                now: Date(timeIntervalSince1970: 10 + 26 * 60)
            ),
            "parent-chat"
        )
    }

    func testCursorLiveHookDoesNotFoldResumeOrNewIntoIdleSession() {
        var idleStub = SessionSnapshot(startTime: Date(timeIntervalSince1970: 100))
        idleStub.source = "cursor-cli"
        idleStub.status = .idle
        idleStub.adeckSurfaceId = "surface-a"
        idleStub.lastActivity = Date(timeIntervalSince1970: 100)

        // Resuming or starting a new chat seconds after Cursor's initial `sessionStart`
        // must never be hijacked as a Task subagent of the idle stub.
        for eventName in ["beforeSubmitPrompt", "sessionStart", "preToolUse", "afterAgentResponse"] {
            XCTAssertNil(
                InternalSessionRouting.cursorChildParentSessionId(
                    source: "cursor-cli",
                    incomingSessionId: "resumed-chat",
                    surfaceId: "surface-a",
                    incomingStartTime: Date(timeIntervalSince1970: 120),
                    eventName: eventName,
                    isLiveHook: true,
                    sessions: ["initial-stub": idleStub],
                    now: Date(timeIntervalSince1970: 120)
                ),
                "Expected live \(eventName) not to fold into idle stub"
            )
        }
    }

    func testCursorLiveHookFoldsExplicitAndTrackedSubagents() {
        XCTAssertEqual(
            InternalSessionRouting.cursorSubagentParentId(
                fromTranscriptPath: "/Users/me/.cursor/projects/demo/agent-transcripts/parent-123/subagents/child-456.jsonl"
            ),
            "parent-123"
        )
        XCTAssertNil(
            InternalSessionRouting.cursorSubagentParentId(
                fromTranscriptPath: "/Users/me/.cursor/projects/demo/agent-transcripts/parent-123/parent-123.jsonl"
            )
        )

        var parent = SessionSnapshot(startTime: Date(timeIntervalSince1970: 100))
        parent.source = "cursor-cli"
        parent.status = .idle
        parent.adeckSurfaceId = "surface-a"
        parent.subagents["tracked-child"] = SubagentState(agentId: "tracked-child", agentType: "Task")

        // Explicit parent_conversation_id / subagents path routes directly to parent.
        XCTAssertEqual(
            InternalSessionRouting.cursorChildParentSessionId(
                source: "cursor-cli",
                incomingSessionId: "new-child",
                surfaceId: "surface-a",
                eventName: "subagentStart",
                explicitParentConversationId: "parent-123",
                hasExplicitSubagentMarker: true,
                isLiveHook: true,
                sessions: ["parent-123": parent],
                now: Date(timeIntervalSince1970: 500)
            ),
            "parent-123"
        )

        // Already-tracked subagent keeps routing trailing Stop even if parent went idle.
        XCTAssertEqual(
            InternalSessionRouting.cursorChildParentSessionId(
                source: "cursor-cli",
                incomingSessionId: "tracked-child",
                surfaceId: "surface-a",
                eventName: "stop",
                isLiveHook: true,
                sessions: ["parent-123": parent],
                now: Date(timeIntervalSince1970: 500)
            ),
            "parent-123"
        )
    }

    func testSubagentLifecycleOnParentWithoutOwnTurnSettlesToIdle() {
        var parent = SessionSnapshot(startTime: Date(timeIntervalSince1970: 100))
        parent.source = "cursor-cli"
        parent.status = .idle
        parent.turnStartedAt = nil
        parent.turnEndedAt = nil
        var sessions = ["parent-stub": parent]

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "beforeSubmitPrompt",
                sessionId: "parent-stub",
                source: "cursor-cli",
                extra: ["agent_id": "child-1", "agent_type": "Task", "prompt": "do work"]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["parent-stub"]?.status, .running)

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "stop",
                sessionId: "parent-stub",
                source: "cursor-cli",
                extra: ["agent_id": "child-1"]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["parent-stub"]?.status, .idle)
        XCTAssertNil(sessions["parent-stub"]?.currentTool)
    }

    func testSubagentPreToolUseAndStopOnActiveParentClearsRunningStatus() {
        var parent = SessionSnapshot(startTime: Date(timeIntervalSince1970: 100))
        parent.source = "cursor-cli"
        parent.status = .processing
        parent.turnStartedAt = Date(timeIntervalSince1970: 105)
        parent.currentTool = nil
        var sessions = ["parent-active": parent]

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "preToolUse",
                sessionId: "parent-active",
                source: "cursor-cli",
                extra: ["agent_id": "child-2", "tool_name": "Shell"]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["parent-active"]?.status, .running)
        XCTAssertEqual(sessions["parent-active"]?.currentTool, "Agent")

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "subagentStop",
                sessionId: "parent-active",
                source: "cursor-cli",
                extra: ["agent_id": "child-2"]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["parent-active"]?.status, .processing)
        XCTAssertNil(sessions["parent-active"]?.currentTool)
    }

    func testCursorSwitchedToolConversationRewritesStaleResumeIdToLiveChat() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cursor-switch-\(UUID().uuidString)", isDirectory: true)
        let transcriptsDir = tmpRoot.appendingPathComponent("agent-transcripts", isDirectory: true)
        let oldDir = transcriptsDir.appendingPathComponent("a1ae8796-old", isDirectory: true)
        let newDir = transcriptsDir.appendingPathComponent("fa55aad2-new", isDirectory: true)
        try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let oldTranscript = oldDir.appendingPathComponent("a1ae8796-old.jsonl").path
        let newTranscript = newDir.appendingPathComponent("fa55aad2-new.jsonl").path
        try "{}".write(toFile: oldTranscript, atomically: true, encoding: .utf8)
        try "{}".write(toFile: newTranscript, atomically: true, encoding: .utf8)

        // Even when `sessions` doesn't have the new chat yet (e.g. first hook is
        // `beforeShellExecution`), sibling on-disk transcript proves `generation_id`
        // is the real switched conversation and replaces both ID and transcript path.
        let fromDisk = InternalSessionRouting.cursorSwitchedToolConversation(
            source: "cursor-cli",
            eventName: "beforeShellExecution",
            rawSessionId: "a1ae8796-old",
            generationId: "fa55aad2-new",
            transcriptPath: oldTranscript,
            hasExplicitSubagentMarker: false,
            sessions: [:],
            resolveTranscriptPath: { _ in nil }
        )
        XCTAssertEqual(fromDisk?.sessionId, "fa55aad2-new")
        XCTAssertEqual(fromDisk?.transcriptPath, newTranscript)

        // When the new chat is already tracked from `beforeSubmitPrompt` before its
        // transcript flushes, `sessions` lookup still rewrites and drops stale path.
        var newSession = SessionSnapshot(startTime: Date(timeIntervalSince1970: 200))
        newSession.source = "cursor-cli"
        newSession.status = .processing
        let fromTracked = InternalSessionRouting.cursorSwitchedToolConversation(
            source: "cursor-cli",
            eventName: "preToolUse",
            rawSessionId: "a1ae8796-old",
            generationId: "pending-new-chat",
            transcriptPath: oldTranscript,
            hasExplicitSubagentMarker: false,
            sessions: ["pending-new-chat": newSession],
            resolveTranscriptPath: { _ in nil }
        )
        XCTAssertEqual(fromTracked?.sessionId, "pending-new-chat")
        XCTAssertNil(fromTracked?.transcriptPath)

        // Random per-turn generation UUIDs (not in sessions and no transcript on disk)
        // must never trigger a rewrite.
        XCTAssertNil(
            InternalSessionRouting.cursorSwitchedToolConversation(
                source: "cursor-cli",
                eventName: "preToolUse",
                rawSessionId: "fa55aad2-new",
                generationId: "random-turn-uuid",
                transcriptPath: newTranscript,
                hasExplicitSubagentMarker: false,
                sessions: ["fa55aad2-new": newSession],
                resolveTranscriptPath: { _ in nil }
            )
        )

        // Explicit subagents and TUI hooks (beforeSubmitPrompt/stop) must never rewrite.
        XCTAssertNil(
            InternalSessionRouting.cursorSwitchedToolConversation(
                source: "cursor-cli",
                eventName: "preToolUse",
                rawSessionId: "a1ae8796-old",
                generationId: "fa55aad2-new",
                transcriptPath: oldTranscript,
                hasExplicitSubagentMarker: true,
                sessions: [:],
                resolveTranscriptPath: { _ in newTranscript }
            )
        )
        XCTAssertNil(
            InternalSessionRouting.cursorSwitchedToolConversation(
                source: "cursor-cli",
                eventName: "beforeSubmitPrompt",
                rawSessionId: "a1ae8796-old",
                generationId: "fa55aad2-new",
                transcriptPath: oldTranscript,
                hasExplicitSubagentMarker: false,
                sessions: [:],
                resolveTranscriptPath: { _ in newTranscript }
            )
        )
    }

    func testCursorLiveHookDoesNotReParentAlreadyTrackedTopLevelSession() {
        var olderStuck = SessionSnapshot(startTime: Date(timeIntervalSince1970: 100))
        olderStuck.source = "cursor-cli"
        olderStuck.status = .processing
        olderStuck.adeckSurfaceId = "surface-a"

        var newerTopLevel = SessionSnapshot(startTime: Date(timeIntervalSince1970: 200))
        newerTopLevel.source = "cursor-cli"
        newerTopLevel.status = .processing
        newerTopLevel.adeckSurfaceId = "surface-a"
        newerTopLevel.lastUserPrompt = "你帮我发起"

        for eventName in ["afterAgentResponse", "stop", "preToolUse", "postToolUse"] {
            XCTAssertNil(
                InternalSessionRouting.cursorChildParentSessionId(
                    source: "cursor-cli",
                    incomingSessionId: "fa55aad2-new",
                    surfaceId: "surface-a",
                    incomingStartTime: Date(timeIntervalSince1970: 210),
                    eventName: eventName,
                    isLiveHook: true,
                    sessions: [
                        "a1ae8796-old": olderStuck,
                        "fa55aad2-new": newerTopLevel,
                    ],
                    now: Date(timeIntervalSince1970: 210)
                ),
                "Expected already-tracked top-level session not to fold on \(eventName)"
            )
        }
    }

    func testSupersededSameProcessCursorCanEvictStuckActiveSibling() {
        let procStart = Date(timeIntervalSince1970: 1_000)
        var stuckOld = SessionSnapshot(startTime: Date(timeIntervalSince1970: 1_100))
        stuckOld.source = "cursor-cli"
        stuckOld.status = .processing
        stuckOld.cliPid = 50486
        stuckOld.cliStartTime = procStart
        stuckOld.adeckSurfaceId = "surface-a"

        var activeClaude = SessionSnapshot(startTime: Date(timeIntervalSince1970: 1_100))
        activeClaude.source = "claude"
        activeClaude.status = .processing
        activeClaude.cliPid = 50487
        activeClaude.cliStartTime = procStart
        activeClaude.adeckSurfaceId = "surface-b"

        XCTAssertEqual(
            InternalSessionRouting.supersededSameProcessSessionIds(
                incomingSessionId: "fa55aad2-new",
                source: "cursor-cli",
                cliPid: 50486,
                cliStartTime: procStart,
                surfaceId: "surface-a",
                isRemote: false,
                isNativeAppMode: false,
                allowSupersedingActiveSameProcessCursor: true,
                sessions: ["a1ae8796-old": stuckOld]
            ),
            ["a1ae8796-old"]
        )

        // Non-Cursor active sessions remain protected even if flag is true.
        XCTAssertEqual(
            InternalSessionRouting.supersededSameProcessSessionIds(
                incomingSessionId: "claude-new",
                source: "claude",
                cliPid: 50487,
                cliStartTime: procStart,
                surfaceId: "surface-b",
                isRemote: false,
                isNativeAppMode: false,
                allowSupersedingActiveSameProcessCursor: true,
                sessions: ["claude-old": activeClaude]
            ),
            []
        )
    }

    func testAdeckCwdWinsOverProcessCwdInExtractMetadata() {
        var sessions = ["sess-1": SessionSnapshot()]
        extractMetadata(
            into: &sessions,
            sessionId: "sess-1",
            event: hookEvent(
                name: "UserPromptSubmit",
                extra: [
                    "cwd": "/Users/me/.claude",
                    "_adeck_cwd": "/Users/me/Projects/agentic-tty1",
                ]
            )
        )
        XCTAssertEqual(sessions["sess-1"]?.cwd, "/Users/me/Projects/agentic-tty1")
    }

    func testCursorChildAfterAgentResponseDoesNotReplaceParentPreview() {
        var parent = SessionSnapshot()
        parent.source = "cursor"
        parent.lastAssistantMessage = "parent reply"
        parent.status = .processing
        var sessions = ["parent-chat": parent]

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "AfterAgentResponse",
                sessionId: "parent-chat",
                source: "cursor",
                extra: [
                    "agent_id": "child-task",
                    "agent_type": "Task",
                    "text": "# Adeck UX & Feature Enhancement Report",
                ]
            ),
            maxHistory: 20
        )

        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions["parent-chat"]?.lastAssistantMessage, "parent reply")
        XCTAssertNotNil(sessions["parent-chat"]?.subagents["child-task"])
    }

    func testTerminalWorkingDirectoryStoreRoundTrip() {
        let surfaceId = "test-surface-\(UUID().uuidString)"
        TerminalWorkingDirectoryStore.update("/tmp/proj", forSurfaceId: surfaceId)
        XCTAssertEqual(TerminalWorkingDirectoryStore.directory(forSurfaceId: surfaceId), "/tmp/proj")
        TerminalWorkingDirectoryStore.remove(surfaceId: surfaceId)
        XCTAssertNil(TerminalWorkingDirectoryStore.directory(forSurfaceId: surfaceId))
    }

    // MARK: - Claude transcript completion

    func testClaudeTranscriptEndTurnAndTurnDurationIsFinished() {
        let tail = """
        {"type":"user","timestamp":"2026-07-25T10:00:00.000Z","message":{"role":"user","content":"hi"}}
        {"type":"assistant","timestamp":"2026-07-25T10:00:01.000Z","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"hello"}]}}
        {"type":"system","subtype":"stop_hook_summary","timestamp":"2026-07-25T10:00:01.100Z"}
        {"type":"system","subtype":"turn_duration","durationMs":1200,"timestamp":"2026-07-25T10:00:01.200Z"}
        """
        let finished = TurnCompletion.claudeFinishedTurnTimestamp(in: tail)
        XCTAssertNotNil(finished)
        let viaAPI = TurnCompletion.finishedAt(
            source: "claude",
            sessionId: "x",
            transcriptPath: nil,
            tail: tail
        )
        XCTAssertNotNil(viaAPI)
    }

    func testClaudeTranscriptMidToolIsNotFinished() {
        let tail = """
        {"type":"user","timestamp":"2026-07-25T10:00:00.000Z","message":{"role":"user","content":"run"}}
        {"type":"assistant","timestamp":"2026-07-25T10:00:01.000Z","message":{"role":"assistant","stop_reason":null,"content":[{"type":"tool_use","name":"Bash"}]}}
        """
        XCTAssertNil(TurnCompletion.claudeFinishedTurnTimestamp(in: tail))
        XCTAssertNil(
            TurnCompletion.finishedAt(
                source: "claude",
                sessionId: "x",
                transcriptPath: nil,
                tail: tail
            )
        )
    }

    func testClaudeNewUserClearsPriorFinishedMarker() {
        let tail = """
        {"type":"user","timestamp":"2026-07-25T10:00:00.000Z","message":{"role":"user","content":"hi"}}
        {"type":"assistant","timestamp":"2026-07-25T10:00:01.000Z","message":{"role":"assistant","stop_reason":"end_turn","content":[]}}
        {"type":"user","timestamp":"2026-07-25T10:01:00.000Z","message":{"role":"user","content":"again"}}
        {"type":"assistant","timestamp":"2026-07-25T10:01:01.000Z","message":{"role":"assistant","stop_reason":null,"content":[{"type":"tool_use","name":"Read"}]}}
        """
        XCTAssertNil(TurnCompletion.claudeFinishedTurnTimestamp(in: tail))
    }

    // MARK: - EventNormalizer regression

    func testCodexTerminalEventsMarkLatestTurnFinished() {
        let finishedTail = """
        {"timestamp":"2026-07-25T14:00:00.000Z","type":"event_msg","payload":{"type":"task_started"}}
        {"timestamp":"2026-07-25T14:00:05.000Z","type":"event_msg","payload":{"type":"task_complete"}}
        {"timestamp":"2026-07-25T14:00:05.100Z","type":"event_msg","payload":{"type":"thread_settings_applied"}}
        """
        XCTAssertNotNil(TurnCompletion.codexRolloutFinishedTurnTimestamp(in: finishedTail))
        XCTAssertTrue(
            TurnCompletion.isLatestTurnFinished(
                source: "codex",
                sessionId: "x",
                transcriptPath: nil,
                tail: finishedTail
            )
        )

        let interruptedTail = """
        {"timestamp":"2026-07-25T14:00:00.000Z","type":"event_msg","payload":{"type":"task_started"}}
        {"timestamp":"2026-07-25T14:00:05.000Z","type":"event_msg","payload":{"type":"turn_aborted","reason":"interrupted"}}
        """
        XCTAssertNotNil(TurnCompletion.codexRolloutFinishedTurnTimestamp(in: interruptedTail))

        let midTurnTail = """
        {"timestamp":"2026-07-25T14:00:00.000Z","type":"event_msg","payload":{"type":"task_started"}}
        {"timestamp":"2026-07-25T14:00:05.000Z","type":"event_msg","payload":{"type":"task_complete"}}
        {"timestamp":"2026-07-25T14:00:05.100Z","type":"event_msg","payload":{"type":"thread_settings_applied"}}
        {"timestamp":"2026-07-25T14:01:00.000Z","type":"event_msg","payload":{"type":"task_started"}}
        """
        XCTAssertNil(TurnCompletion.codexRolloutFinishedTurnTimestamp(in: midTurnTail))
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldReviveFromDiskActivity(
                source: "codex",
                status: .idle,
                turnEnded: false,
                hasProcessMonitor: true,
                diskActivityAge: 1,
                transcriptSaysTurnFinished: true
            )
        )
    }

    func testEventNormalizerStopAndSessionEnd() {
        XCTAssertEqual(EventNormalizer.normalize("stop"), "Stop")
        XCTAssertEqual(EventNormalizer.normalize("session_end"), "SessionEnd")
        XCTAssertEqual(EventNormalizer.normalize("sessionEnd"), "SessionEnd")
        XCTAssertEqual(EventNormalizer.normalize("afterAgentResponse"), "AfterAgentResponse")
        XCTAssertEqual(EventNormalizer.normalize("BeforeAgent"), "UserPromptSubmit")
        XCTAssertEqual(EventNormalizer.normalize("AfterAgent"), "Stop")
        XCTAssertEqual(EventNormalizer.normalize("agentStop"), "Stop")
        XCTAssertEqual(EventNormalizer.normalize("pre_llm_call"), "UserPromptSubmit")
        XCTAssertEqual(EventNormalizer.normalize("post_llm_call"), "Stop")
        XCTAssertEqual(EventNormalizer.normalize("on_session_end"), "Stop")
        XCTAssertEqual(EventNormalizer.normalize("Stop"), "Stop")
    }

    func testCursorAfterAgentResponseRemainsActiveUntilStop() {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "SessionStart", source: "cursor"),
            maxHistory: 20
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "afterAgentResponse",
                source: "cursor",
                extra: ["text": "done"]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .processing)
        XCTAssertNil(sessions["sess-1"]?.turnEndedAt)
        XCTAssertEqual(sessions["sess-1"]?.lastAssistantMessage, "done")

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "beforeShellExecution",
                source: "cursor",
                extra: ["tool_name": "Shell"]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .running)
        XCTAssertEqual(sessions["sess-1"]?.currentTool, "Shell")

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "stop", source: "cursor"),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .idle)
        XCTAssertNotNil(sessions["sess-1"]?.turnEndedAt)
    }

    func testCursorTranscriptToolUseMeansTurnStillRunning() {
        let tail = """
        {"role":"user","message":{"content":[{"type":"text","text":"fix it"}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"Checking"},{"type":"tool_use","name":"Shell"}]}}
        """
        XCTAssertNil(TurnCompletion.cursorFinishedTurnTimestamp(in: tail))
        XCTAssertTrue(AgentLifecyclePolicy.policy(for: "cursor-cli").allowDiskRevive)
        XCTAssertTrue(AgentLifecyclePolicy.policy(for: "cursor-cli").turnCompleteFromTranscript)
        XCTAssertEqual(AgentLifecyclePolicy.policy(for: "cursor-cli").transcriptCompletionSettleTime, 3)
        XCTAssertTrue(
            AgentLifecyclePolicy.shouldReviveFromDiskActivity(
                source: "cursor-cli",
                status: .idle,
                turnEnded: false,
                hasProcessMonitor: true,
                diskActivityAge: 1,
                transcriptSaysTurnFinished: false
            )
        )
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldReviveFromDiskActivity(
                source: "cursor-cli",
                status: .idle,
                turnEnded: false,
                hasProcessMonitor: true,
                diskActivityAge: 1,
                transcriptSaysTurnFinished: true
            )
        )
    }

    func testCursorTranscriptRequiresExplicitTurnEndedMarker() {
        // Mid-turn text-only assistant lines (e.g. oversize blob placeholders or
        // intermediate commentary before further tools) must not complete the turn.
        let textOnlyTail = """
        {"role":"user","message":{"content":[{"type":"text","text":"fix it"}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"[Oversize transcript blob omitted: 12.0 MB]"}]}}
        """
        XCTAssertNil(TurnCompletion.cursorFinishedTurnTimestamp(in: textOnlyTail))

        let commentaryTail = """
        {"role":"user","message":{"content":[{"type":"text","text":"fix it"}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"Checking next..."}]}}
        """
        XCTAssertNil(TurnCompletion.cursorFinishedTurnTimestamp(in: commentaryTail))

        let finishedTail = """
        {"role":"user","message":{"content":[{"type":"text","text":"fix it"}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"Done"}]}}
        {"type":"turn_ended","status":"success"}
        """
        XCTAssertNotNil(TurnCompletion.cursorFinishedTurnTimestamp(in: finishedTail))

        let abortedAfterToolTail = """
        {"role":"user","message":{"content":[{"type":"text","text":"fix it"}]}}
        {"role":"assistant","message":{"content":[{"type":"tool_use","name":"Shell"}]}}
        {"type":"turn_ended","status":"aborted","error":"User aborted"}
        """
        XCTAssertNotNil(TurnCompletion.cursorFinishedTurnTimestamp(in: abortedAfterToolTail))
    }

    func testCursorTranscriptNewUserPromptClearsPreviousCompletion() {
        let tail = """
        {"role":"user","message":{"content":[{"type":"text","text":"first"}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"Done"}]}}
        {"type":"turn_ended","status":"success"}
        {"role":"user","message":{"content":[{"type":"text","text":"follow up"}]}}
        """
        XCTAssertNil(TurnCompletion.cursorFinishedTurnTimestamp(in: tail))
    }

    func testGeminiAgentLifecycleUsesTopLevelTurnEvents() {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "BeforeAgent", source: "gemini", extra: ["prompt": "inspect"]),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .processing)
        XCTAssertEqual(sessions["sess-1"]?.lastUserPrompt, "inspect")

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "AfterAgent", source: "gemini"),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .idle)
        XCTAssertNotNil(sessions["sess-1"]?.turnEndedAt)
    }

    func testTraeResponseDoesNotEndTurnBeforeStop() {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "beforeSubmitPrompt", source: "trae", extra: ["prompt": "inspect"]),
            maxHistory: 20
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "afterAgentResponse", source: "trae", extra: ["text": "checking"]),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .processing)
        XCTAssertNil(sessions["sess-1"]?.turnEndedAt)

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "beforeShellExecution", source: "trae", extra: ["tool_name": "Shell"]),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .running)
    }

    func testCopilotAndHermesCompletionEventsStopTurn() {
        let cases = [
            (source: "copilot", start: "userPromptSubmitted", stop: "agentStop"),
            (source: "hermes", start: "pre_llm_call", stop: "post_llm_call"),
        ]
        for item in cases {
            var sessions: [String: SessionSnapshot] = [:]
            _ = reduceEvent(
                sessions: &sessions,
                event: hookEvent(name: item.start, source: item.source, extra: ["prompt": "inspect"]),
                maxHistory: 20
            )
            XCTAssertEqual(sessions["sess-1"]?.status, .processing, item.source)

            _ = reduceEvent(
                sessions: &sessions,
                event: hookEvent(name: item.stop, source: item.source),
                maxHistory: 20
            )
            XCTAssertEqual(sessions["sess-1"]?.status, .idle, item.source)
            XCTAssertNotNil(sessions["sess-1"]?.turnEndedAt, item.source)
        }
    }

    func testIdleSessionCleanupWaitsForMonitoredCLIExit() {
        XCTAssertFalse(AgentLifecyclePolicy.shouldRemoveIdleSession(
            status: .idle,
            hasProcessMonitor: true,
            idleMinutes: 120,
            userTimeout: 30
        ))
        XCTAssertTrue(AgentLifecyclePolicy.shouldRemoveIdleSession(
            status: .idle,
            hasProcessMonitor: false,
            idleMinutes: 30,
            userTimeout: 30
        ))
        XCTAssertFalse(AgentLifecyclePolicy.shouldRemoveIdleSession(
            status: .processing,
            hasProcessMonitor: false,
            idleMinutes: 120,
            userTimeout: 30
        ))
    }

    // MARK: - Idle-prompt notification & stale subagent recovery

    func testIdlePromptNotificationSettlesStaleDeferredSubagentsToIdle() {
        var sessions: [String: SessionSnapshot] = [:]
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Four subagents start earlier in the session and never receive SubagentStop.
        for i in 1...4 {
            _ = reduceEvent(
                sessions: &sessions,
                event: hookEvent(
                    name: "SubagentStart",
                    extra: ["agent_id": "stale-\(i)", "agent_type": "Explore"]
                ),
                maxHistory: 20,
                now: t0
            )
        }

        // Later turn completes with Stop, deferred because subagents still appear active.
        let tStop = t0.addingTimeInterval(120)
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "UserPromptSubmit", extra: ["prompt": "What is upstream?"]),
            maxHistory: 20,
            now: tStop.addingTimeInterval(-12)
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "Stop"),
            maxHistory: 20,
            now: tStop
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .running)
        XCTAssertTrue(sessions["sess-1"]?.completionDeferredForSubagents == true)

        // 60s later Claude fires Notification(idle_prompt): stale subagents must clear and settle idle.
        let tIdle = tStop.addingTimeInterval(60)
        let effects = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "Notification",
                extra: [
                    "notification_type": "idle_prompt",
                    "message": "Claude is waiting for your input",
                ]
            ),
            maxHistory: 20,
            now: tIdle
        )

        XCTAssertEqual(sessions["sess-1"]?.status, .idle)
        XCTAssertTrue(sessions["sess-1"]?.subagents.isEmpty == true)
        XCTAssertFalse(sessions["sess-1"]?.completionDeferredForSubagents == true)
        XCTAssertNil(sessions["sess-1"]?.currentTool)
        XCTAssertNil(sessions["sess-1"]?.toolDescription)
        XCTAssertEqual(sessions["sess-1"]?.turnEndedAt, tIdle)
        XCTAssertTrue(effects.contains(.enqueueCompletion(sessionId: "sess-1")))
    }

    func testIdlePromptNotificationWithoutTypeSettlesMissedStopSession() {
        var sessions: [String: SessionSnapshot] = [:]
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "UserPromptSubmit", extra: ["prompt": "hello"]),
            maxHistory: 20,
            now: t0
        )
        let effects = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "Notification",
                extra: ["message": "Claude is waiting for your input"]
            ),
            maxHistory: 20,
            now: t0.addingTimeInterval(65)
        )

        XCTAssertEqual(sessions["sess-1"]?.status, .idle)
        XCTAssertNil(sessions["sess-1"]?.currentTool)
        XCTAssertNil(sessions["sess-1"]?.toolDescription)
        XCTAssertNotNil(sessions["sess-1"]?.turnEndedAt)
        XCTAssertTrue(effects.contains(.enqueueCompletion(sessionId: "sess-1")))
    }

    func testIdlePromptNotificationKeepsRecentlyActiveSubagentWithoutCorruptingToolDescription() {
        var sessions: [String: SessionSnapshot] = [:]
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "SubagentStart",
                extra: ["agent_id": "live-1", "agent_type": "Explore"]
            ),
            maxHistory: 20,
            now: t0
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "Stop"),
            maxHistory: 20,
            now: t0.addingTimeInterval(5)
        )
        // Subagent ran a tool 10s before idle_prompt arrived.
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "PreToolUse",
                extra: ["agent_id": "live-1", "tool_name": "Grep"]
            ),
            maxHistory: 20,
            now: t0.addingTimeInterval(55)
        )

        let effects = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "Notification",
                extra: [
                    "notification_type": "idle_prompt",
                    "message": "Claude is waiting for your input",
                ]
            ),
            maxHistory: 20,
            now: t0.addingTimeInterval(65)
        )

        XCTAssertEqual(sessions["sess-1"]?.status, .running)
        XCTAssertEqual(sessions["sess-1"]?.subagents.count, 1)
        XCTAssertNotEqual(sessions["sess-1"]?.toolDescription, "Claude is waiting for your input")
        XCTAssertFalse(effects.contains(.enqueueCompletion(sessionId: "sess-1")))
    }

    func testOutOfOrderPostToolUseDoesNotResurrectStoppedSubagent() {
        var sessions: [String: SessionSnapshot] = [:]
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "SubagentStart",
                extra: ["agent_id": "child-1", "agent_type": "Explore"]
            ),
            maxHistory: 20,
            now: t0
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "SubagentStop", extra: ["agent_id": "child-1"]),
            maxHistory: 20,
            now: t0.addingTimeInterval(10)
        )
        XCTAssertTrue(sessions["sess-1"]?.subagents.isEmpty == true)

        // Late PostToolUse and immediate PreToolUse racing after SubagentStop must not recreate it.
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "PostToolUse",
                extra: ["agent_id": "child-1", "tool_name": "Read"]
            ),
            maxHistory: 20,
            now: t0.addingTimeInterval(11)
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "PreToolUse",
                extra: ["agent_id": "child-1", "tool_name": "Read"]
            ),
            maxHistory: 20,
            now: t0.addingTimeInterval(12)
        )
        XCTAssertTrue(sessions["sess-1"]?.subagents.isEmpty == true)

        // Explicit SubagentStart (e.g. resumed child) clears the tombstone cleanly.
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "SubagentStart",
                extra: ["agent_id": "child-1", "agent_type": "Explore"]
            ),
            maxHistory: 20,
            now: t0.addingTimeInterval(20)
        )
        XCTAssertEqual(sessions["sess-1"]?.subagents.count, 1)
    }

    func testReconcileStaleSubagentsPrunesFinishedAndTimedOutChildren() {
        var sessions: [String: SessionSnapshot] = [:]
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "SubagentStart",
                extra: ["agent_id": "finished-child", "agent_type": "Explore"]
            ),
            maxHistory: 20,
            now: t0
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "SubagentStart",
                extra: ["agent_id": "silent-child", "agent_type": "Explore"]
            ),
            maxHistory: 20,
            now: t0
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "Stop"),
            maxHistory: 20,
            now: t0.addingTimeInterval(5)
        )

        // At t+30s: finished-child is marked finished on disk; silent-child is still within 120s timeout.
        let earlyEffects = reconcileStaleSubagents(
            in: &sessions,
            sessionId: "sess-1",
            diskStates: [
                "finished-child": .finished,
                "silent-child": .unknown,
            ],
            now: t0.addingTimeInterval(30)
        )
        XCTAssertNil(sessions["sess-1"]?.subagents["finished-child"])
        XCTAssertNotNil(sessions["sess-1"]?.subagents["silent-child"])
        XCTAssertEqual(sessions["sess-1"]?.status, .running)
        XCTAssertTrue(earlyEffects.isEmpty)

        // At t+130s: silent-child has been inactive > 120s with deferred completion -> pruned and settled idle.
        let lateEffects = reconcileStaleSubagents(
            in: &sessions,
            sessionId: "sess-1",
            diskStates: ["silent-child": .unknown],
            now: t0.addingTimeInterval(130)
        )
        XCTAssertTrue(sessions["sess-1"]?.subagents.isEmpty == true)
        XCTAssertEqual(sessions["sess-1"]?.status, .idle)
        XCTAssertFalse(sessions["sess-1"]?.completionDeferredForSubagents == true)
        XCTAssertEqual(lateEffects, [.enqueueCompletion(sessionId: "sess-1")])
    }

    func testReconcileStaleSubagentsKeepsChildWithRecentTranscriptWrites() {
        var sessions: [String: SessionSnapshot] = [:]
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "SubagentStart",
                extra: ["agent_id": "bg-1", "agent_type": "Explore"]
            ),
            maxHistory: 20,
            now: t0
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "Stop"),
            maxHistory: 20,
            now: t0.addingTimeInterval(5)
        )

        // Even 200s after start, recent transcript writes keep the background child alive.
        let now = t0.addingTimeInterval(200)
        let effects = reconcileStaleSubagents(
            in: &sessions,
            sessionId: "sess-1",
            diskStates: ["bg-1": .active(lastModified: now.addingTimeInterval(-10))],
            now: now
        )
        XCTAssertEqual(sessions["sess-1"]?.subagents.count, 1)
        XCTAssertEqual(sessions["sess-1"]?.status, .running)
        XCTAssertTrue(effects.isEmpty)
    }

    func testClaudeTurnCompletionRespectsPendingBackgroundAgentsAndReadsSubagentMeta() throws {
        let pendingTail = """
        {"type":"user","timestamp":"2026-11-30T08:00:00.000Z","message":{"role":"user","content":"investigate"}}
        {"type":"assistant","timestamp":"2026-11-30T08:02:54.000Z","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"working"}]}}
        {"type":"system","subtype":"turn_duration","pendingBackgroundAgentCount":1,"timestamp":"2026-11-30T08:02:54.220Z"}
        """
        XCTAssertNil(TurnCompletion.claudeFinishedTurnTimestamp(in: pendingTail))

        let completedTail = """
        {"type":"user","timestamp":"2026-11-30T08:04:52.000Z","message":{"role":"user","content":"summary"}}
        {"type":"assistant","timestamp":"2026-11-30T08:05:05.010Z","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"done"}]}}
        {"type":"system","subtype":"turn_duration","timestamp":"2026-11-30T08:05:05.235Z"}
        """
        XCTAssertNotNil(TurnCompletion.claudeFinishedTurnTimestamp(in: completedTail))

        // Verify on-disk Claude subagent .meta.json / .jsonl inspection
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-subagent-test-\(UUID().uuidString)", isDirectory: true)
        let subDir = tmpDir.appendingPathComponent("sess-abc/subagents", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let transcriptPath = tmpDir.appendingPathComponent("sess-abc.jsonl").path
        try Data(#"{"finished":true}"#.utf8)
            .write(to: subDir.appendingPathComponent("agent-done1.meta.json"))
        try Data(#"{"stoppedByUser":true}"#.utf8)
            .write(to: subDir.appendingPathComponent("agent-stop1.meta.json"))
        try Data(#"{"type":"assistant"}"#.utf8)
            .write(to: subDir.appendingPathComponent("agent-live1.jsonl"))

        XCTAssertEqual(
            TurnCompletion.claudeSubagentDiskState(transcriptPath: transcriptPath, agentId: "done1"),
            .finished
        )
        XCTAssertEqual(
            TurnCompletion.claudeSubagentDiskState(transcriptPath: transcriptPath, agentId: "stop1"),
            .finished
        )
        if case .active(let mtime) = TurnCompletion.claudeSubagentDiskState(
            transcriptPath: transcriptPath,
            agentId: "live1"
        ) {
            XCTAssertNotNil(mtime)
        } else {
            XCTFail("Expected .active disk state for live1")
        }
        XCTAssertEqual(
            TurnCompletion.claudeSubagentDiskState(transcriptPath: transcriptPath, agentId: "missing1"),
            .unknown
        )
    }

    func testStopFailureNormalizesToInterruptedIdleStop() {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "UserPromptSubmit", extra: ["prompt": "check"]),
            maxHistory: 20
        )
        let effects = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "StopFailure", extra: ["error": "rate limit exceeded"]),
            maxHistory: 20
        )

        XCTAssertEqual(sessions["sess-1"]?.status, .errored)
        XCTAssertTrue(sessions["sess-1"]?.interrupted == true)
        XCTAssertEqual(sessions["sess-1"]?.lastErrorMessage, "rate limit exceeded")
        XCTAssertNotNil(sessions["sess-1"]?.turnEndedAt)
        XCTAssertTrue(effects.contains(.enqueueCompletion(sessionId: "sess-1")))
        XCTAssertTrue(effects.contains(.playSound("StopFailure")))
        XCTAssertFalse(effects.contains(.playSound("Stop")))
    }

    func testPostCompactClearsCompactingToolDescription() {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "PreCompact", source: "traecli"),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.toolDescription, "Compacting context\u{2026}")

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "PostCompact", source: "traecli"),
            maxHistory: 20
        )
        XCTAssertNil(sessions["sess-1"]?.toolDescription)
    }

    func testClaudeTranscriptTreatsUserInterruptAsFinishedAndIgnoresLocalSlashCommands() {
        let interruptedTail = """
        {"type":"user","timestamp":"2026-11-30T08:00:00.000Z","message":{"role":"user","content":"run build"}}
        {"type":"assistant","timestamp":"2026-11-30T08:00:05.000Z","message":{"role":"assistant","content":[{"type":"text","text":"working"}]}}
        {"type":"user","timestamp":"2026-11-30T08:00:08.000Z","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}
        """
        XCTAssertNotNil(TurnCompletion.claudeFinishedTurnTimestamp(in: interruptedTail))

        let localCommandAfterFinishTail = """
        {"type":"user","timestamp":"2026-11-30T08:00:00.000Z","message":{"role":"user","content":"explain"}}
        {"type":"assistant","timestamp":"2026-11-30T08:00:10.000Z","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"done"}]}}
        {"type":"system","subtype":"turn_duration","timestamp":"2026-11-30T08:00:10.100Z"}
        {"type":"user","timestamp":"2026-11-30T08:00:20.000Z","message":{"role":"user","content":"<local-command-caveat>local</local-command-caveat>"}}
        {"type":"user","timestamp":"2026-11-30T08:00:20.200Z","message":{"role":"user","content":"<command-name>/model</command-name>"}}
        """
        XCTAssertNotNil(TurnCompletion.claudeFinishedTurnTimestamp(in: localCommandAfterFinishTail))
    }

    func testCursorStaleTurnEndedOnDiskDoesNotCompleteNewTurn() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-cursor-turn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let transcriptURL = tmpDir.appendingPathComponent("sess-1.jsonl")
        let turn1Contents = """
        {"role":"user","message":{"content":[{"type":"text","text":"turn 1"}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"done 1"}]}}
        {"type":"turn_ended","status":"success"}
        """
        try Data(turn1Contents.utf8).write(to: transcriptURL)
        let turn1FinishedAt = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes(
            [.modificationDate: turn1FinishedAt],
            ofItemAtPath: transcriptURL.path
        )

        // Reading from disk must report the file's real mtime, not Date().
        let diskFinishedAt = try XCTUnwrap(
            TurnCompletion.finishedAt(
                source: "cursor-cli",
                sessionId: "sess-1",
                transcriptPath: transcriptURL.path
            )
        )
        XCTAssertEqual(diskFinishedAt.timeIntervalSince1970, turn1FinishedAt.timeIntervalSince1970, accuracy: 1.0)

        // Turn 2 starts later via beforeSubmitPrompt before Cursor writes any new checkpoint.
        let turn2StartedAt = turn1FinishedAt.addingTimeInterval(60)
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "beforeSubmitPrompt", source: "cursor-cli", extra: ["prompt": "turn 2"]),
            maxHistory: 20,
            now: turn2StartedAt
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .processing)
        XCTAssertEqual(sessions["sess-1"]?.turnStartedAt, turn2StartedAt)

        // Heartbeat must reject the stale Turn 1 transcript even after settle time.
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldIdleFinishedTranscript(
                source: "cursor-cli",
                status: .processing,
                elapsed: 15,
                transcriptSaysTurnFinished: true,
                turnStartedAt: sessions["sess-1"]?.turnStartedAt,
                transcriptFinishedAt: diskFinishedAt
            )
        )

        // Once Turn 2 genuinely writes turn_ended after turn2StartedAt, fallback can settle it.
        let turn2FinishedAt = turn2StartedAt.addingTimeInterval(20)
        try FileManager.default.setAttributes(
            [.modificationDate: turn2FinishedAt],
            ofItemAtPath: transcriptURL.path
        )
        let freshFinishedAt = try XCTUnwrap(
            TurnCompletion.finishedAt(
                source: "cursor-cli",
                sessionId: "sess-1",
                transcriptPath: transcriptURL.path
            )
        )
        XCTAssertTrue(
            AgentLifecyclePolicy.shouldIdleFinishedTranscript(
                source: "cursor-cli",
                status: .processing,
                elapsed: 10,
                transcriptSaysTurnFinished: true,
                turnStartedAt: sessions["sess-1"]?.turnStartedAt,
                transcriptFinishedAt: freshFinishedAt
            )
        )
    }

    func testCursorModernHookNormalizationSubagentTrackingAndThoughtGuard() {
        XCTAssertEqual(EventNormalizer.normalize("postToolUseFailure"), "PostToolUseFailure")
        XCTAssertEqual(EventNormalizer.normalize("subagentStart"), "SubagentStart")
        XCTAssertEqual(EventNormalizer.normalize("subagentStop"), "SubagentStop")
        XCTAssertEqual(EventNormalizer.normalize("preCompact"), "PreCompact")

        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "beforeSubmitPrompt", source: "cursor-cli", extra: ["prompt": "investigate"]),
            maxHistory: 20
        )

        // Internal reasoning prose must never be misclassified as an idle_prompt.
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "afterAgentThought",
                source: "cursor-cli",
                extra: ["text": "The user is waiting for your input"]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .processing)
        XCTAssertNil(sessions["sess-1"]?.turnEndedAt)

        // Cursor subagentStart/subagentStop use subagent_id and subagent_type.
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "subagentStart",
                source: "cursor-cli",
                extra: ["subagent_id": "sub-1", "subagent_type": "explore"]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.activeSubagentCount, 1)
        XCTAssertEqual(sessions["sess-1"]?.subagents["sub-1"]?.agentType, "explore")

        // Parent stop defers completion while subagent is active.
        let stopEffects = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "stop", source: "cursor-cli"),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .running)
        XCTAssertTrue(sessions["sess-1"]?.completionDeferredForSubagents == true)
        XCTAssertFalse(stopEffects.contains(.enqueueCompletion(sessionId: "sess-1")))

        // Subagent stop resolves deferred completion.
        let subStopEffects = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "subagentStop",
                source: "cursor-cli",
                extra: ["subagent_id": "sub-1", "subagent_type": "explore"]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .idle)
        XCTAssertEqual(sessions["sess-1"]?.activeSubagentCount, 0)
        XCTAssertTrue(subStopEffects.contains(.enqueueCompletion(sessionId: "sess-1")))
    }

    func testSubagentMetadataCaptureAndCompletedSubagentArchiving() {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "UserPromptSubmit"),
            maxHistory: 20
        )

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "SubagentStart",
                extra: [
                    "agent_id": "sub-root",
                    "agent_type": "Explore",
                    "description": "Trace NLE publishing paths",
                    "agent_transcript_path": "/tmp/sess-1/subagents/agent-sub-root.jsonl",
                ]
            ),
            maxHistory: 20
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "SubagentStart",
                extra: [
                    "agent_id": "sub-child",
                    "agent_type": "Explore",
                    "parent_agent_id": "sub-root",
                    "task": "Inspect EditorPack",
                    "subagent_transcript_path": "/tmp/sess-1/subagents/agent-sub-child.jsonl",
                ]
            ),
            maxHistory: 20
        )

        XCTAssertEqual(sessions["sess-1"]?.activeSubagentCount, 2)
        XCTAssertEqual(sessions["sess-1"]?.subagents["sub-root"]?.taskDescription, "Trace NLE publishing paths")
        XCTAssertEqual(sessions["sess-1"]?.subagents["sub-root"]?.transcriptPath, "/tmp/sess-1/subagents/agent-sub-root.jsonl")
        XCTAssertEqual(sessions["sess-1"]?.subagents["sub-child"]?.parentAgentId, "sub-root")
        XCTAssertEqual(sessions["sess-1"]?.subagents["sub-child"]?.taskDescription, "Inspect EditorPack")

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "SubagentStop",
                extra: [
                    "agent_id": "sub-child",
                    "agent_type": "Explore",
                ]
            ),
            maxHistory: 20
        )

        XCTAssertEqual(sessions["sess-1"]?.activeSubagentCount, 1)
        XCTAssertNil(sessions["sess-1"]?.subagents["sub-child"])
        let archived = sessions["sess-1"]?.completedSubagents["sub-child"]
        XCTAssertNotNil(archived)
        XCTAssertEqual(archived?.status, .idle)
        XCTAssertEqual(archived?.parentAgentId, "sub-root")
        XCTAssertEqual(archived?.taskDescription, "Inspect EditorPack")
        XCTAssertEqual(archived?.transcriptPath, "/tmp/sess-1/subagents/agent-sub-child.jsonl")
        XCTAssertNotNil(archived?.endedAt)

        // Resuming the same subagent moves it back out of completedSubagents.
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(
                name: "SubagentStart",
                extra: [
                    "agent_id": "sub-child",
                    "agent_type": "Explore",
                ]
            ),
            maxHistory: 20
        )
        XCTAssertNotNil(sessions["sess-1"]?.subagents["sub-child"])
        XCTAssertNil(sessions["sess-1"]?.completedSubagents["sub-child"])
    }

    func testShouldCompleteTurnFromTranscript() {
        let turnStart = Date(timeIntervalSince1970: 1_000)
        let afterStart = TranscriptTurnEvent(kind: .completed, timestamp: Date(timeIntervalSince1970: 1_010))
        let beforeStart = TranscriptTurnEvent(kind: .completed, timestamp: Date(timeIntervalSince1970: 990))
        let started = TranscriptTurnEvent(kind: .started, timestamp: Date(timeIntervalSince1970: 1_010))

        // Cursor CLI active session settles immediately on transcript turn_ended.
        XCTAssertTrue(
            AgentLifecyclePolicy.shouldCompleteTurnFromTranscript(
                source: "cursor-cli",
                status: .processing,
                activeSubagentCount: 0,
                isRemote: false,
                turnStartedAt: turnStart,
                latestTurnEvent: afterStart
            )
        )
        XCTAssertTrue(
            AgentLifecyclePolicy.shouldCompleteTurnFromTranscript(
                source: "cursor",
                status: .running,
                activeSubagentCount: 0,
                isRemote: false,
                turnStartedAt: turnStart,
                latestTurnEvent: afterStart
            )
        )
        // Codex also completes from transcript.
        XCTAssertTrue(
            AgentLifecyclePolicy.shouldCompleteTurnFromTranscript(
                source: "codex",
                status: .processing,
                activeSubagentCount: 0,
                isRemote: false,
                turnStartedAt: turnStart,
                latestTurnEvent: afterStart
            )
        )
        // Reject stale previous-turn completion timestamp.
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldCompleteTurnFromTranscript(
                source: "cursor-cli",
                status: .processing,
                activeSubagentCount: 0,
                isRemote: false,
                turnStartedAt: turnStart,
                latestTurnEvent: beforeStart
            )
        )
        // Reject waiting states, active subagents, remote sessions, non-completed events,
        // and sources with turnCompleteFromTranscript disabled (e.g. gemini).
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldCompleteTurnFromTranscript(
                source: "cursor-cli",
                status: .waitingApproval,
                activeSubagentCount: 0,
                isRemote: false,
                turnStartedAt: turnStart,
                latestTurnEvent: afterStart
            )
        )
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldCompleteTurnFromTranscript(
                source: "cursor-cli",
                status: .processing,
                activeSubagentCount: 1,
                isRemote: false,
                turnStartedAt: turnStart,
                latestTurnEvent: afterStart
            )
        )
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldCompleteTurnFromTranscript(
                source: "cursor-cli",
                status: .processing,
                activeSubagentCount: 0,
                isRemote: true,
                turnStartedAt: turnStart,
                latestTurnEvent: afterStart
            )
        )
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldCompleteTurnFromTranscript(
                source: "cursor-cli",
                status: .processing,
                activeSubagentCount: 0,
                isRemote: false,
                turnStartedAt: turnStart,
                latestTurnEvent: started
            )
        )
        XCTAssertFalse(
            AgentLifecyclePolicy.shouldCompleteTurnFromTranscript(
                source: "gemini",
                status: .processing,
                activeSubagentCount: 0,
                isRemote: false,
                turnStartedAt: turnStart,
                latestTurnEvent: afterStart
            )
        )
    }

    func testVisibleMessageShowsClaudePlanCommandWithArgsAndHidesBarePlan() throws {
        let planWithPrompt: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": """
                <command-name>/plan</command-name>
                <command-message>plan</command-message>
                <command-args>Design remote SSH agent status aggregation</command-args>
                """,
            ],
        ]
        let visible = try XCTUnwrap(JSONLTailer.visibleMessage(from: planWithPrompt))
        XCTAssertEqual(visible.role, .user)
        XCTAssertEqual(visible.text, "/plan Design remote SSH agent status aggregation")

        let barePlan: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": """
                <command-name>/plan</command-name>
                <command-message>plan</command-message>
                <command-args></command-args>
                """,
            ],
        ]
        XCTAssertNil(JSONLTailer.visibleMessage(from: barePlan))
        XCTAssertTrue(JSONLTailer.isClaudeLocalCommandText("<command-name>/plan</command-name><command-args></command-args>"))
        XCTAssertFalse(JSONLTailer.isClaudeLocalCommandText("<command-name>/plan</command-name><command-args>Fix bug</command-args>"))
    }

    func testVisibleMessageAllowsSubagentPromptWhenIncludeSidechainIsTrue() throws {
        let subagentPrompt: [String: Any] = [
            "type": "user",
            "isSidechain": true,
            "promptSource": "subagent",
            "message": [
                "role": "user",
                "content": "Explore Adeck transcript parsing",
            ],
        ]
        XCTAssertNil(JSONLTailer.visibleMessage(from: subagentPrompt, includeSidechain: false))
        let visible = try XCTUnwrap(JSONLTailer.visibleMessage(from: subagentPrompt, includeSidechain: true))
        XCTAssertEqual(visible.role, .user)
        XCTAssertEqual(visible.text, "Explore Adeck transcript parsing")
    }

    func testClaudeFinishedTurnClearsOnPlanWithPromptAndSkillInvocation() {
        let completedFollowedByPlanPrompt = """
        {"type":"assistant","timestamp":"2026-12-09T08:00:10.000Z","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Done"}]}}
        {"type":"user","timestamp":"2026-12-09T08:00:20.000Z","message":{"role":"user","content":"<command-name>/plan</command-name><command-message>plan</command-message><command-args>Investigate remote SSH agents</command-args>"}}
        """
        XCTAssertNil(TurnCompletion.claudeFinishedTurnTimestamp(in: completedFollowedByPlanPrompt))

        let completedFollowedBySkill = """
        {"type":"assistant","timestamp":"2026-12-09T08:00:10.000Z","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Done"}]}}
        {"type":"user","timestamp":"2026-12-09T08:00:20.000Z","message":{"role":"user","content":"<command-name>/build-macos-app</command-name><command-message>build-macos-app</command-message>"}}
        """
        XCTAssertNil(TurnCompletion.claudeFinishedTurnTimestamp(in: completedFollowedBySkill))

        let completedFollowedByBarePlan = """
        {"type":"assistant","timestamp":"2026-12-09T08:00:10.000Z","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Done"}]}}
        {"type":"user","timestamp":"2026-12-09T08:00:20.000Z","message":{"role":"user","content":"<command-name>/plan</command-name><command-message>plan</command-message><command-args></command-args>"}}
        """
        XCTAssertNotNil(TurnCompletion.claudeFinishedTurnTimestamp(in: completedFollowedByBarePlan))
    }

    func testCursorPreToolUseReopensSettledTurnWhileSuppressingImmediatePostStopRace() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var sessions: [String: SessionSnapshot] = [:]

        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "SessionStart", source: "cursor-cli"),
            maxHistory: 20,
            now: t0
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "Stop", source: "cursor-cli"),
            maxHistory: 20,
            now: t0.addingTimeInterval(10)
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .idle)
        XCTAssertEqual(sessions["sess-1"]?.turnEndedAt, t0.addingTimeInterval(10))

        // Immediate post-Stop race (< 5s) must stay suppressed.
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "PreToolUse", source: "cursor-cli", extra: ["tool_name": "Shell"]),
            maxHistory: 20,
            now: t0.addingTimeInterval(12)
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .idle)
        XCTAssertNil(sessions["sess-1"]?.currentTool)
        XCTAssertEqual(sessions["sess-1"]?.turnEndedAt, t0.addingTimeInterval(10))

        // Follow-up Cursor PreToolUse after settle (>= 5s) reopens the turn even if
        // beforeSubmitPrompt was never delivered (e.g. Claude-hook fallback).
        _ = reduceEvent(
            sessions: &sessions,
            event: hookEvent(name: "PreToolUse", source: "cursor-cli", extra: ["tool_name": "Shell"]),
            maxHistory: 20,
            now: t0.addingTimeInterval(16)
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .running)
        XCTAssertEqual(sessions["sess-1"]?.currentTool, "Shell")
        XCTAssertNil(sessions["sess-1"]?.turnEndedAt)
        XCTAssertEqual(sessions["sess-1"]?.turnStartedAt, t0.addingTimeInterval(16))

        // Non-Cursor sessions (Claude) remain strictly latched until UserPromptSubmit.
        var claudeSessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &claudeSessions,
            event: hookEvent(name: "Stop", source: "claude"),
            maxHistory: 20,
            now: t0
        )
        _ = reduceEvent(
            sessions: &claudeSessions,
            event: hookEvent(name: "PreToolUse", source: "claude", extra: ["tool_name": "Bash"]),
            maxHistory: 20,
            now: t0.addingTimeInterval(60)
        )
        XCTAssertEqual(claudeSessions["sess-1"]?.status, .idle)
        XCTAssertNotNil(claudeSessions["sess-1"]?.turnEndedAt)
    }
}
