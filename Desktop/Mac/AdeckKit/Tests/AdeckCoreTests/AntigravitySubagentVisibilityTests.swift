import Foundation
import SQLite3
import XCTest
@testable import AdeckHUD
@testable import AdeckCore

final class AntigravitySubagentVisibilityTests: XCTestCase {
    func testSummariesDatabasePathFollowsTranscriptDataDirectory() {
        XCTAssertEqual(
            AntigravityLineageReader.summariesDatabasePath(
                transcriptPath: "/Users/t/.gemini/antigravity-cli/brain/conv-1/.system_generated/logs/transcript.jsonl"
            ),
            "/Users/t/.gemini/antigravity-cli/conversation_summaries.db"
        )
        XCTAssertEqual(
            AntigravityLineageReader.summariesDatabasePath(transcriptPath: nil, homeDirectory: "/Users/t"),
            "/Users/t/.gemini/antigravity-cli/conversation_summaries.db"
        )
    }

    func testLineageReaderClassifiesRootChildAndMissingRows() throws {
        let dbPath = try makeSummariesDatabase(rows: [
            ("root-conv", "", 0),
            ("child-conv", "root-conv", 1),
            ("orphan-nested", "", 2),
        ])

        XCTAssertEqual(AntigravityLineageReader.lineage(conversationId: "root-conv", databasePath: dbPath), .root)
        XCTAssertEqual(
            AntigravityLineageReader.lineage(conversationId: "child-conv", databasePath: dbPath),
            .child(parentConversationId: "root-conv")
        )
        XCTAssertEqual(
            AntigravityLineageReader.lineage(conversationId: "orphan-nested", databasePath: dbPath),
            .child(parentConversationId: "")
        )
        XCTAssertNil(AntigravityLineageReader.lineage(conversationId: "unknown", databasePath: dbPath))
        XCTAssertNil(AntigravityLineageReader.lineage(conversationId: "root-conv", databasePath: dbPath + ".missing"))
    }

    @MainActor
    func testSubagentHookEventsNeverCreateACard() throws {
        let state = AppState()
        state.antigravityLineageReader = { conversationId, _ in
            switch conversationId {
            case "parent-conv": return .root
            case "child-conv": return .child(parentConversationId: "parent-conv")
            default: return nil
            }
        }

        state.handleEvent(try agyEvent("UserPromptSubmit", sessionId: "parent-conv"))
        state.handleEvent(try agyEvent("UserPromptSubmit", sessionId: "child-conv"))
        state.handleEvent(try agyEvent("Stop", sessionId: "child-conv"))

        XCTAssertNotNil(state.sessions["parent-conv"])
        XCTAssertNil(state.sessions["child-conv"])
        XCTAssertEqual(state.totalSessionCount, 1)
    }

    @MainActor
    func testCardCreatedBeforeLineageIsKnownIsRemovedOnceResolved() throws {
        let state = AppState()
        var lineage: AntigravityConversationLineage?
        state.antigravityLineageReader = { _, _ in lineage }

        let t0 = Date()
        state.handleEvent(try agyEvent("UserPromptSubmit", sessionId: "late-child"))
        XCTAssertNotNil(state.sessions["late-child"])

        lineage = .child(parentConversationId: "parent-conv")
        XCTAssertTrue(state.pruneAntigravitySubagentSessions(
            now: t0.addingTimeInterval(AppState.antigravityLineageRetryInterval + 1)
        ))
        XCTAssertNil(state.sessions["late-child"])
    }

    @MainActor
    func testUnresolvedConversationIsTreatedAsRootAfterGiveUpWindow() {
        let state = AppState()
        var lookups = 0
        state.antigravityLineageReader = { _, _ in
            lookups += 1
            return nil
        }
        let t0 = Date(timeIntervalSince1970: 1_000)

        XCTAssertNil(state.resolveAntigravityLineage(conversationId: "gemini-conv", transcriptPath: nil, now: t0))
        XCTAssertNil(state.resolveAntigravityLineage(
            conversationId: "gemini-conv",
            transcriptPath: nil,
            now: t0.addingTimeInterval(0.2)
        ))
        XCTAssertEqual(lookups, 1, "lookups for an unknown id are throttled")

        XCTAssertEqual(state.resolveAntigravityLineage(
            conversationId: "gemini-conv",
            transcriptPath: nil,
            now: t0.addingTimeInterval(AppState.antigravityLineageGiveUpInterval)
        ), .root)
    }

    @MainActor
    func testNonAntigravityEventsSkipLineageLookup() throws {
        let state = AppState()
        var lookups = 0
        state.antigravityLineageReader = { _, _ in
            lookups += 1
            return .child(parentConversationId: "x")
        }
        let data = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "claude-conv",
            "_source": "claude",
            "prompt": "hi",
        ])
        state.handleEvent(try XCTUnwrap(HookEvent(from: data)))

        XCTAssertNotNil(state.sessions["claude-conv"])
        XCTAssertEqual(lookups, 0)
    }

    // MARK: - Helpers

    private func agyEvent(_ name: String, sessionId: String) throws -> HookEvent {
        let data = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": name,
            "session_id": sessionId,
            "_source": "google-antigravity",
            "prompt": "work",
        ])
        return try XCTUnwrap(HookEvent(from: data))
    }

    private func makeSummariesDatabase(rows: [(String, String, Int)]) throws -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-lineage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let dbPath = directory.appendingPathComponent("conversation_summaries.db").path

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        defer { sqlite3_close_v2(db) }
        var sql = """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                parent_conversation_id TEXT NOT NULL DEFAULT '',
                nesting_depth INTEGER NOT NULL DEFAULT 0
            );
            """
        for (id, parent, depth) in rows {
            sql += "INSERT INTO conversation_summaries VALUES ('\(id)', '\(parent)', \(depth));"
        }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        return dbPath
    }
}
