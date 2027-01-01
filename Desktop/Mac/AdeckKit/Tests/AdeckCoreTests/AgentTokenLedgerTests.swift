import Foundation
import Testing
@testable import AdeckCore

@Suite
struct AgentTokenLedgerTests {
    @Test
    func recordsCursorHookAndDeduplicatesByGenerationID() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-ledger-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ledgerURL = dir.appendingPathComponent("ledger.jsonl")

        let ledger = AgentTokenLedger(fileURL: ledgerURL)

        let afterAgentResponse: [String: Any] = [
            "hook_event_name": "afterAgentResponse",
            "conversation_id": "conv-123",
            "generation_id": "gen-abc",
            "model": "claude-sonnet-4-6",
            "input_tokens": 12000,
            "output_tokens": 450,
            "cache_read_tokens": 9000,
            "cache_write_tokens": 1000,
            "workspace_roots": ["/tmp/demo"]
        ]
        #expect(ledger.recordHookPayload(afterAgentResponse) != nil)

        // Cursor emits a follow-up `stop` hook with the exact same generation_id.
        let stopHook: [String: Any] = [
            "hook_event_name": "stop",
            "conversation_id": "conv-123",
            "generation_id": "gen-abc",
            "model": "claude-sonnet-4-6",
            "input_tokens": 12000,
            "output_tokens": 450,
            "cache_read_tokens": 9000,
            "cache_write_tokens": 1000
        ]
        #expect(ledger.recordHookPayload(stopHook) == nil)

        // Second generation in the same conversation should accumulate.
        let secondTurn: [String: Any] = [
            "hook_event_name": "afterAgentResponse",
            "conversation_id": "conv-123",
            "generation_id": "gen-def",
            "model": "claude-sonnet-4-6",
            "input_tokens": 15000,
            "output_tokens": 550,
            "cache_read_tokens": 11000,
            "cache_write_tokens": 500
        ]
        #expect(ledger.recordHookPayload(secondTurn) != nil)

        let turns = ledger.turns(sourceID: "cursor", sessionID: "conv-123")
        #expect(turns.count == 2)
        #expect(turns[0].inputTokens == 12000)
        #expect(turns[0].outputTokens == 450)
        #expect(turns[0].cacheReadTokens == 9000)
        #expect(turns[0].cacheWriteTokens == 1000)
        #expect(turns[0].cwd == "/tmp/demo")

        // Reloading from disk should preserve both turns and still deduplicate.
        let reloaded = AgentTokenLedger(fileURL: ledgerURL)
        #expect(reloaded.turns(sourceID: "cursor", sessionID: "conv-123").count == 2)
        #expect(reloaded.recordHookPayload(afterAgentResponse) == nil)
    }

    @Test
    func clampsCursorHookInputToAtLeastCacheSum() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-ledger-clamp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ledger = AgentTokenLedger(fileURL: dir.appendingPathComponent("ledger.jsonl"))

        let payload: [String: Any] = [
            "hook_event_name": "afterAgentResponse",
            "conversation_id": "conv-clamp",
            "generation_id": "gen-1",
            "input_tokens": 500,
            "output_tokens": 100,
            "cache_read_tokens": 800,
            "cache_write_tokens": 200
        ]
        #expect(ledger.recordHookPayload(payload) != nil)
        let turns = ledger.turns(sourceID: "cursor", sessionID: "conv-clamp")
        #expect(turns.count == 1)
        #expect(turns[0].inputTokens == 1000)
    }

    @Test
    func hookNormalizerFallsBackToConversationIDWhenSessionIDMissing() throws {
        let json = """
        {"hook_event_name":"afterAgentResponse","conversation_id":"cursor-conv-9","model":"gpt-5.4","input_tokens":100,"output_tokens":20}
        """
        let normalized = try #require(HookRequestNormalizer.normalize(
            payload: Data(json.utf8),
            metadata: HookTransportMetadata(
                source: "cursor",
                event: "afterAgentResponse",
                immediateParentPID: 100,
                workingDirectory: "/tmp",
                tty: nil,
                environment: [:]
            ),
            ancestry: [(100, "/Applications/Cursor.app/Contents/MacOS/Cursor")]
        ))
        let parsed = try #require(
            JSONSerialization.jsonObject(with: normalized) as? [String: Any]
        )
        #expect(parsed["session_id"] as? String == "cursor-conv-9")
        #expect(parsed["hook_event_name"] as? String == "afterAgentResponse")
    }
}
