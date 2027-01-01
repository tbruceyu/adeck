import Foundation
import XCTest
@testable import AdeckCore

final class AppBuildInfoTests: XCTestCase {
    func testReadsAdeckCommitFirstAndFallsBackToGhosttyCommit() {
        let primary = AppBuildInfo(infoDictionary: [
            "CFBundleShortVersionString": "0.2.6",
            "CFBundleVersion": "660",
            "AdeckCommit": "af3ebbd91c0d4e5f6a7b8c9d0e1f2a3b4c5d6e7f",
            "GhosttyCommit": "1111111",
        ])
        XCTAssertEqual(primary.shortVersion, "0.2.6")
        XCTAssertEqual(primary.build, "660")
        XCTAssertEqual(primary.commit, "af3ebbd91c0d4e5f6a7b8c9d0e1f2a3b4c5d6e7f")
        XCTAssertEqual(primary.shortCommit, "af3ebbd")
        XCTAssertEqual(
            primary.commitURL?.absoluteString,
            "https://github.com/tbruceyu/adeck/commit/af3ebbd91c0d4e5f6a7b8c9d0e1f2a3b4c5d6e7f"
        )
        XCTAssertEqual(primary.displayVersion(fallback: "0.0.0"), "0.2.6 (660 · af3ebbd)")
        XCTAssertEqual(
            primary.displayVersion(fallback: "0.0.0", edition: .standalone),
            "0.2.6 (660 · af3ebbd · Standalone)"
        )
        XCTAssertEqual(
            primary.displayVersion(fallback: "0.0.0", edition: .official),
            "0.2.6 (660 · af3ebbd · Official)"
        )
        XCTAssertEqual(
            primary.diagnosticSummary(),
            "Adeck 0.2.6 (Build 660, Commit af3ebbd)"
        )
        XCTAssertEqual(
            primary.diagnosticSummary(includeFullCommit: true),
            "Adeck 0.2.6 (Build 660, Commit af3ebbd91c0d4e5f6a7b8c9d0e1f2a3b4c5d6e7f)"
        )
        XCTAssertEqual(
            primary.diagnosticSummary(includeFullCommit: true, edition: .standalone),
            "Adeck 0.2.6 (Build 660, Commit af3ebbd91c0d4e5f6a7b8c9d0e1f2a3b4c5d6e7f, Edition Standalone)"
        )
        XCTAssertEqual(
            primary.diagnosticSummary(edition: .official),
            "Adeck 0.2.6 (Build 660, Commit af3ebbd, Edition Official)"
        )

        let fallback = AppBuildInfo(infoDictionary: [
            "CFBundleShortVersionString": "0.2.6",
            "AdeckCommit": "$(ADECK_GIT_COMMIT)",
            "GhosttyCommit": "  7e6ea2d  ",
        ])
        XCTAssertEqual(fallback.commit, "7e6ea2d")
        XCTAssertEqual(fallback.shortCommit, "7e6ea2d")
        XCTAssertEqual(fallback.displayVersion(fallback: "0.0.0"), "0.2.6 (7e6ea2d)")
    }

    func testIgnoresUnexpandedOrUnknownCommitPlaceholders() {
        let empty = AppBuildInfo(infoDictionary: [
            "CFBundleShortVersionString": "0.2.6",
            "CFBundleVersion": "660",
            "AdeckCommit": "$(ADECK_GIT_COMMIT)",
            "GhosttyCommit": "unknown",
        ])
        XCTAssertNil(empty.commit)
        XCTAssertNil(empty.shortCommit)
        XCTAssertNil(empty.commitURL)
        XCTAssertEqual(empty.displayVersion(fallback: "0.0.0"), "0.2.6 (660)")
        XCTAssertEqual(empty.diagnosticSummary(), "Adeck 0.2.6 (Build 660)")
    }

    func testRejectsNonHexCommitURL() {
        let custom = AppBuildInfo(shortVersion: "0.2.6", build: "660", commit: "not-a-sha!")
        XCTAssertEqual(custom.commit, "not-a-sha!")
        XCTAssertNil(custom.commitURL)
    }

    func testMainExecutableUUIDMatchesMachOFormat() {
        if let uuid = AppBuildInfo.mainExecutableUUID() {
            XCTAssertNotNil(UUID(uuidString: uuid))
        }
    }
}
