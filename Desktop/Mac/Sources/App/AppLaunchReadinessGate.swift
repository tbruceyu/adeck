import Foundation

/// Single-shot main-actor barrier that delays post-restore agent automation
/// (terminal auto-resume and AdeckDaemon handover recovery) until core startup
/// services (`AdeckHUDManager`, `RemoteAccessController`, channel hooks) have
/// finished initializing.
@MainActor
final class AppLaunchReadinessGate {
    static let shared = AppLaunchReadinessGate()

    private(set) var isReady: Bool = false
    private var waiters: [@MainActor () -> Void] = []

    init(initiallyReady: Bool = false) {
        self.isReady = initiallyReady
    }

    /// Execute `block` immediately if startup services are ready, or queue it
    /// to run in FIFO order once `markServicesReady()` is called.
    func whenReady(_ block: @escaping @MainActor () -> Void) {
        if isReady {
            block()
        } else {
            waiters.append(block)
        }
    }

    /// Signal that startup services are online and flush all queued waiters.
    func markServicesReady() {
        guard !isReady else { return }
        isReady = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter()
        }
    }

    /// Reset gate state for unit testing.
    func resetForTesting(isReady: Bool = false) {
        self.isReady = isReady
        self.waiters.removeAll()
    }
}
