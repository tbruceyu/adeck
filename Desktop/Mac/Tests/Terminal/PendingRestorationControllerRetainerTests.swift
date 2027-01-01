import Foundation
import Testing
@testable import Adeck

@Suite
@MainActor
struct PendingRestoreRetainerTests {
    private final class Token {}

    @Test func retainsControllerUntilWindowIsReleased() {
        let retainer = PendingRestorationControllerRetainer()
        let window = Token()
        weak var weakController: Token?

        do {
            let controller = Token()
            weakController = controller
            retainer.retain(controller, for: window)
        }

        #expect(weakController != nil)
        #expect(retainer.contains(window: window))
        #expect(retainer.count == 1)

        retainer.release(for: window)

        #expect(weakController == nil)
        #expect(!retainer.contains(window: window))
        #expect(retainer.count == 0)
    }

    @Test func retainingSameWindowReplacesControllerWithoutGrowingPool() {
        let retainer = PendingRestorationControllerRetainer()
        let window = Token()
        let first = Token()
        let second = Token()

        retainer.retain(first, for: window)
        retainer.retain(second, for: window)

        #expect(retainer.count == 1)
        #expect(retainer.contains(window: window))
    }
}
