import Foundation

/// Coalesces event bursts without debounce starvation. The first request runs
/// immediately; later requests within the throttle window share one trailing
/// execution whose deadline is never moved later by newer events.
@MainActor
public final class BoundedEventCoalescer {
    public typealias Action = @MainActor () -> Void

    private let throttleNanoseconds: UInt64
    private let maximumLatencyNanoseconds: UInt64
    private let action: Action
    private var lastExecution: ContinuousClock.Instant?
    private var burstStartedAt: ContinuousClock.Instant?
    private var scheduledTask: Task<Void, Never>?
    private var pending = false
    private var generation: UInt64 = 0

    public init(
        throttle: Duration,
        maximumLatency: Duration,
        action: @escaping Action
    ) {
        throttleNanoseconds = Self.nanoseconds(throttle)
        maximumLatencyNanoseconds = max(
            Self.nanoseconds(maximumLatency),
            Self.nanoseconds(throttle)
        )
        self.action = action
    }

    public func request() {
        let now = ContinuousClock.now
        guard let lastExecution else {
            execute(at: now)
            return
        }
        let throttleDeadline = lastExecution.advanced(by: .nanoseconds(Int64(throttleNanoseconds)))
        if now >= throttleDeadline, scheduledTask == nil {
            execute(at: now)
            return
        }

        pending = true
        if burstStartedAt == nil { burstStartedAt = now }
        guard scheduledTask == nil else { return }

        let burstDeadline = burstStartedAt!.advanced(
            by: .nanoseconds(Int64(maximumLatencyNanoseconds))
        )
        let deadline = min(throttleDeadline, burstDeadline)
        let currentGeneration = generation
        scheduledTask = Task { [weak self] in
            try? await ContinuousClock().sleep(until: deadline)
            guard !Task.isCancelled, let self, self.generation == currentGeneration else { return }
            self.scheduledTask = nil
            guard self.pending else { return }
            self.pending = false
            self.burstStartedAt = nil
            self.execute(at: ContinuousClock.now)
        }
    }

    public func cancel() {
        generation &+= 1
        scheduledTask?.cancel()
        scheduledTask = nil
        pending = false
        burstStartedAt = nil
        lastExecution = nil
    }

    private func execute(at instant: ContinuousClock.Instant) {
        lastExecution = instant
        pending = false
        burstStartedAt = nil
        action()
    }

    private static func nanoseconds(_ duration: Duration) -> UInt64 {
        let components = duration.components
        let seconds = max(components.seconds, 0)
        let attoseconds = max(components.attoseconds, 0)
        let secondPart = UInt64(clamping: seconds) * 1_000_000_000
        let fractionalPart = UInt64(clamping: attoseconds / 1_000_000_000)
        return max(secondPart + fractionalPart, 1)
    }
}
