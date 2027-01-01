import XCTest
@testable import AdeckCore

final class SessionOwnershipPolicyTests: XCTestCase {
    func testClaudeAndCursorRejectCwdAndRecencyHeuristics() {
        for source in ["claude", "cursor", "cursor-cli", "cursor-agent"] {
            XCTAssertFalse(
                SessionOwnershipPolicy.allowsHeuristicBinding(source: source),
                "Expected heuristic binding to be disabled for \(source)"
            )
            XCTAssertFalse(
                SessionOwnershipPolicy.shouldRestorePersistedMessages(source: source),
                "Expected persisted message restore to be disabled for \(source)"
            )
        }
    }

    func testOtherProvidersKeepExistingDiscoveryFallbacks() {
        XCTAssertTrue(SessionOwnershipPolicy.allowsHeuristicBinding(source: "codex"))
        XCTAssertTrue(SessionOwnershipPolicy.allowsHeuristicBinding(source: "traecli"))
        XCTAssertTrue(SessionOwnershipPolicy.shouldRestorePersistedMessages(source: "codex"))
    }
}
