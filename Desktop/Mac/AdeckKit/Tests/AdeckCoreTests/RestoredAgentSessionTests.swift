import XCTest
@testable import AdeckCore

final class RestoredAgentSessionTests: XCTestCase {
    func testProviderIdentitySurvivesWithoutALiveProcessOrRecentActivity() throws {
        let surfaceId = UUID().uuidString
        let record = try XCTUnwrap(RestoredAgentSession(
            surfaceId: surfaceId.lowercased(), sessionId: "internal-key",
            providerSessionId: " provider-id ", source: "claude",
            lastActivity: Date(timeIntervalSince1970: 1)))
        XCTAssertEqual(record.surfaceId, surfaceId)
        XCTAssertEqual(record.sessionId, "provider-id")
        XCTAssertEqual(record.source, "claude")
        XCTAssertNil(record.permissionMode)

        let withPermission = try XCTUnwrap(RestoredAgentSession(
            surfaceId: surfaceId, sessionId: "internal-key",
            providerSessionId: "provider-id", source: "claude",
            lastActivity: Date(timeIntervalSince1970: 2),
            permissionMode: " bypassPermissions "))
        XCTAssertEqual(withPermission.permissionMode, "bypassPermissions")

        let blankPermission = try XCTUnwrap(RestoredAgentSession(
            surfaceId: surfaceId, sessionId: "internal-key",
            providerSessionId: "provider-id", source: "claude",
            lastActivity: Date(timeIntervalSince1970: 3),
            permissionMode: "   "))
        XCTAssertNil(blankPermission.permissionMode)
    }

    func testLatestSessionIsIndexedByExactSurface() throws {
        let first = UUID().uuidString
        let second = UUID().uuidString
        let older = try record(surfaceId: first, sessionId: "older", time: 1)
        let newer = try record(surfaceId: first, sessionId: "newer", time: 2)
        let other = try record(surfaceId: second, sessionId: "other", time: 3)
        let index = RestoredAgentSession.latestBySurface([newer, other, older])
        XCTAssertEqual(index[first]?.sessionId, "newer")
        XCTAssertEqual(index[second]?.sessionId, "other")
        XCTAssertNil(index[UUID().uuidString])
    }

    func testInvalidOrUnboundSavedSessionsAreIgnored() {
        XCTAssertNil(RestoredAgentSession(surfaceId: nil, sessionId: "id",
            providerSessionId: nil, source: "claude", lastActivity: .distantPast))
        XCTAssertNil(RestoredAgentSession(surfaceId: "not-a-surface", sessionId: "id",
            providerSessionId: nil, source: "claude", lastActivity: .distantPast))
        XCTAssertNil(RestoredAgentSession(surfaceId: UUID().uuidString, sessionId: " ",
            providerSessionId: " ", source: "claude", lastActivity: .distantPast))
        XCTAssertNil(RestoredAgentSession(surfaceId: UUID().uuidString, sessionId: "id",
            providerSessionId: nil, source: "unknown-agent", lastActivity: .distantPast))
    }

    func testSyntheticSessionIDsAreRejectedAndDoNotOverrideRealProviderIDs() throws {
        let surfaceId = UUID().uuidString
        for synthetic in [
            "osc7501:\(surfaceId)",
            "live-surface:\(surfaceId)",
            "live:\(surfaceId)",
            "codexapp:\(surfaceId)",
            "   ",
        ] {
            XCTAssertTrue(SessionSnapshot.isSyntheticSessionId(synthetic))
            XCTAssertNil(RestoredAgentSession(
                surfaceId: surfaceId,
                sessionId: synthetic,
                providerSessionId: nil,
                source: "google-antigravity",
                lastActivity: .distantPast
            ))
            XCTAssertNil(RestoredAgentSession(
                surfaceId: surfaceId,
                sessionId: synthetic,
                providerSessionId: synthetic,
                source: "google-antigravity",
                lastActivity: .distantPast
            ))

            var snapshot = SessionSnapshot(startTime: .distantPast)
            XCTAssertNil(snapshot.realProviderSessionId(sessionId: synthetic))
            snapshot.providerSessionId = "real-conv-123"
            XCTAssertEqual(snapshot.realProviderSessionId(sessionId: synthetic), "real-conv-123")
        }

        XCTAssertFalse(SessionSnapshot.isSyntheticSessionId("real-conv-123"))
        let upgraded = try XCTUnwrap(RestoredAgentSession(
            surfaceId: surfaceId,
            sessionId: "osc7501:\(surfaceId)",
            providerSessionId: "real-conv-123",
            source: "google-antigravity",
            lastActivity: Date(timeIntervalSince1970: 10)
        ))
        XCTAssertEqual(upgraded.sessionId, "real-conv-123")
    }

    private func record(surfaceId: String, sessionId: String, time: TimeInterval) throws -> RestoredAgentSession {
        try XCTUnwrap(RestoredAgentSession(surfaceId: surfaceId, sessionId: sessionId,
            providerSessionId: nil, source: "claude", lastActivity: Date(timeIntervalSince1970: time)))
    }
}
