import XCTest
@testable import AdeckHUD

@MainActor
final class EventSignalsTests: XCTestCase {
    func testPublicSignalNamesAreStable() {
        XCTAssertEqual(
            Notification.Name.agentSessionStateDidChange.rawValue,
            "dev.adeck.mac.agentSessionStateDidChange"
        )
        XCTAssertEqual(
            Notification.Name.agentTranscriptStoreDidChange.rawValue,
            "dev.adeck.mac.agentTranscriptStoreDidChange"
        )
    }

    func testBoundedEventCoalescerCollapsesQuietBurst() async {
        let fired = expectation(description: "coalesced action fired")
        let coalescer = BoundedEventCoalescer(
            throttleInterval: 0.05,
            maximumDelay: 0.2
        )
        var fireCount = 0

        for _ in 0..<3 {
            coalescer.submit {
                fireCount += 1
                fired.fulfill()
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        await fulfillment(of: [fired], timeout: 1)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(fireCount, 1)
    }

    func testBoundedEventCoalescerDeliversContinuousBurst() async throws {
        let fired = expectation(description: "bounded action fired")
        let coalescer = BoundedEventCoalescer(
            throttleInterval: 0.08,
            maximumDelay: 0.2
        )
        var firstFireTime: TimeInterval?
        let start = ProcessInfo.processInfo.systemUptime

        for _ in 0..<7 {
            coalescer.submit {
                if firstFireTime == nil {
                    firstFireTime = ProcessInfo.processInfo.systemUptime
                    fired.fulfill()
                }
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }

        await fulfillment(of: [fired], timeout: 1)
        coalescer.cancel()
        let elapsed = try XCTUnwrap(firstFireTime) - start
        XCTAssertLessThan(elapsed, 0.3)
    }
}
