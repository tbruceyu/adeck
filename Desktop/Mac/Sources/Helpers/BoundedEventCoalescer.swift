import Foundation

/// Coalesces bursts of main-thread events while guaranteeing that a sustained
/// stream is delivered no later than `maximumDelay` after the first event.
@MainActor
final class BoundedEventCoalescer {
    private let delay: Duration
    private let maximumDelay: Duration
    private var debounceTask: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?
    private var pendingAction: (() -> Void)?

    init(delay: Duration, maximumDelay: Duration) {
        precondition(delay > .zero)
        precondition(maximumDelay >= delay)
        self.delay = delay
        self.maximumDelay = maximumDelay
    }

    deinit {
        debounceTask?.cancel()
        deadlineTask?.cancel()
    }

    func submit(_ action: @escaping () -> Void) {
        pendingAction = action
        debounceTask?.cancel()
        debounceTask = Task { [weak self, delay] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            self?.fire()
        }

        guard deadlineTask == nil else { return }
        deadlineTask = Task { [weak self, maximumDelay] in
            do {
                try await Task.sleep(for: maximumDelay)
            } catch {
                return
            }
            self?.fire()
        }
    }

    func cancel() {
        debounceTask?.cancel()
        debounceTask = nil
        deadlineTask?.cancel()
        deadlineTask = nil
        pendingAction = nil
    }

    private func fire() {
        let action = pendingAction
        pendingAction = nil
        debounceTask?.cancel()
        debounceTask = nil
        deadlineTask?.cancel()
        deadlineTask = nil
        action?()
    }
}
