import Foundation

public extension Notification.Name {
    /// Posted when AdeckHUD's hook-tracked agent session snapshots change.
    static let agentSessionStateDidChange = Notification.Name(
        "dev.adeck.mac.agentSessionStateDidChange"
    )

    /// User-info key containing every terminal surface affected by a session
    /// state change, including surfaces whose final session was removed.
    static let agentSessionSurfaceIDsKey = "dev.adeck.mac.agentSessionSurfaceIDs"

    /// Posted when an agent transcript store reports filesystem activity.
    static let agentTranscriptStoreDidChange = Notification.Name(
        "dev.adeck.mac.agentTranscriptStoreDidChange"
    )
}

/// Coalesces a burst until it has been quiet for `throttleInterval`, while
/// guaranteeing that continuous input is delivered within `maximumDelay`.
@MainActor
final class BoundedEventCoalescer {
    private let throttleInterval: TimeInterval
    private let maximumDelay: TimeInterval
    private var burstStartedAt: TimeInterval?
    private var pendingTask: Task<Void, Never>?
    private var generation = 0

    init(throttleInterval: TimeInterval, maximumDelay: TimeInterval) {
        precondition(throttleInterval >= 0)
        precondition(maximumDelay >= throttleInterval)
        self.throttleInterval = throttleInterval
        self.maximumDelay = maximumDelay
    }

    func submit(_ action: @escaping @MainActor () -> Void) {
        let now = ProcessInfo.processInfo.systemUptime
        let burstStart = burstStartedAt ?? now
        burstStartedAt = burstStart
        let deadline = min(now + throttleInterval, burstStart + maximumDelay)
        let delay = max(0, deadline - now)

        generation &+= 1
        let scheduledGeneration = generation
        pendingTask?.cancel()
        pendingTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            self?.fire(action, generation: scheduledGeneration)
        }
    }

    func cancel() {
        generation &+= 1
        pendingTask?.cancel()
        pendingTask = nil
        burstStartedAt = nil
    }

    private func fire(_ action: @MainActor () -> Void, generation scheduledGeneration: Int) {
        guard scheduledGeneration == generation else { return }
        pendingTask = nil
        burstStartedAt = nil
        action()
    }

    deinit {
        pendingTask?.cancel()
    }
}
