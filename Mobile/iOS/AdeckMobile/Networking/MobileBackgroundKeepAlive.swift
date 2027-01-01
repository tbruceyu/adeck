import Foundation
import UIKit

/// Abstraction over `UIApplication` background task APIs so lifecycle behavior
/// can be verified deterministically in Swift Testing unit tests.
@MainActor
protocol MobileBackgroundTaskDriver: AnyObject {
    var backgroundTimeRemaining: TimeInterval { get }
    func beginBackgroundTask(
        withName name: String?,
        expirationHandler handler: (@Sendable () -> Void)?
    ) -> UIBackgroundTaskIdentifier
    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier)
}

@MainActor
final class UIKitBackgroundTaskDriver: MobileBackgroundTaskDriver {
    var backgroundTimeRemaining: TimeInterval {
        UIApplication.shared.backgroundTimeRemaining
    }

    func beginBackgroundTask(
        withName name: String?,
        expirationHandler handler: (@Sendable () -> Void)?
    ) -> UIBackgroundTaskIdentifier {
        UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: handler)
    }

    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        UIApplication.shared.endBackgroundTask(identifier)
    }
}

/// Manages a bounded iOS background keep-alive window (~25s) so quick app switches
/// (checking messages, copying OTPs/snippets) keep active WebRTC/WebSocket
/// connections alive with zero teardown, while still gracefully closing sockets
/// right before iOS suspends the process.
@MainActor
final class MobileBackgroundKeepAliveController {
    static let defaultMaxGraceSeconds: TimeInterval = 25
    static let defaultSafetyMarginSeconds: TimeInterval = 3
    static let defaultCloseFlushSeconds: TimeInterval = 0.35

    private let driver: any MobileBackgroundTaskDriver
    private let maxGraceSeconds: TimeInterval
    private let safetyMarginSeconds: TimeInterval
    private let closeFlushSeconds: TimeInterval

    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var graceTask: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?
    private var isInBackground = false
    private(set) var didSuspendConnections = false

    init(
        driver: any MobileBackgroundTaskDriver = UIKitBackgroundTaskDriver(),
        maxGraceSeconds: TimeInterval = MobileBackgroundKeepAliveController.defaultMaxGraceSeconds,
        safetyMarginSeconds: TimeInterval = MobileBackgroundKeepAliveController.defaultSafetyMarginSeconds,
        closeFlushSeconds: TimeInterval = MobileBackgroundKeepAliveController.defaultCloseFlushSeconds
    ) {
        self.driver = driver
        self.maxGraceSeconds = maxGraceSeconds
        self.safetyMarginSeconds = safetyMarginSeconds
        self.closeFlushSeconds = closeFlushSeconds
    }

    deinit {
        graceTask?.cancel()
        flushTask?.cancel()
    }

    /// Computes how long to keep sockets alive before proactively suspending.
    static func computeGraceDuration(
        backgroundTimeRemaining: TimeInterval,
        maxGraceSeconds: TimeInterval,
        safetyMarginSeconds: TimeInterval
    ) -> TimeInterval {
        if !backgroundTimeRemaining.isFinite || backgroundTimeRemaining > 3_600 {
            // `UIApplication.backgroundTimeRemaining` can transiently report `.greatestFiniteMagnitude`
            // right as the scene transitions; fall back to our bounded grace ceiling.
            return max(0.5, maxGraceSeconds)
        }
        let floor = min(0.25, max(0.01, maxGraceSeconds))
        let budget = min(maxGraceSeconds, backgroundTimeRemaining - safetyMarginSeconds)
        return max(floor, budget)
    }

    /// Begins the bounded keep-alive grace period when the app moves to `.background`.
    /// `onSuspend` is invoked at most once right before the background task ends (either
    /// when the grace timer elapses or when iOS invokes the expiration handler).
    func enterBackground(onSuspend: @escaping @MainActor () -> Void) {
        guard !isInBackground else { return }
        isInBackground = true
        didSuspendConnections = false
        graceTask?.cancel()
        graceTask = nil
        flushTask?.cancel()
        flushTask = nil

        let taskID = driver.beginBackgroundTask(withName: "adeck.keepalive") { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleSystemExpiration(onSuspend: onSuspend)
            }
        }
        backgroundTaskID = taskID

        // If the OS refused a background task (`.invalid`), suspend immediately so sockets
        // close cleanly rather than freezing in a half-open state.
        guard taskID != .invalid else {
            performSuspendIfNeeded(onSuspend: onSuspend)
            return
        }

        let graceSeconds = Self.computeGraceDuration(
            backgroundTimeRemaining: driver.backgroundTimeRemaining,
            maxGraceSeconds: maxGraceSeconds,
            safetyMarginSeconds: safetyMarginSeconds
        )
        let nanos = UInt64(graceSeconds * 1_000_000_000)
        graceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self, self.isInBackground else { return }
            self.graceTask = nil
            self.performSuspendIfNeeded(onSuspend: onSuspend)
            let flushNanos = UInt64(max(0, self.closeFlushSeconds) * 1_000_000_000)
            if flushNanos > 0 {
                self.flushTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: flushNanos)
                    guard !Task.isCancelled, let self else { return }
                    self.flushTask = nil
                    self.endBackgroundTaskIfNeeded()
                }
            } else {
                self.endBackgroundTaskIfNeeded()
            }
        }
    }

    /// Cancels any pending keep-alive timer and ends the background task when returning
    /// to `.active`. Returns `true` if connections were suspended while backgrounded and
    /// need a fresh stream restart, or `false` if connections were kept alive seamlessly.
    @discardableResult
    func becomeActive() -> Bool {
        let wasSuspended = didSuspendConnections
        isInBackground = false
        didSuspendConnections = false
        graceTask?.cancel()
        graceTask = nil
        flushTask?.cancel()
        flushTask = nil
        endBackgroundTaskIfNeeded()
        return wasSuspended
    }

    private func handleSystemExpiration(onSuspend: @escaping @MainActor () -> Void) {
        graceTask?.cancel()
        graceTask = nil
        flushTask?.cancel()
        flushTask = nil
        if isInBackground {
            performSuspendIfNeeded(onSuspend: onSuspend)
        }
        endBackgroundTaskIfNeeded()
    }

    private func performSuspendIfNeeded(onSuspend: @MainActor () -> Void) {
        guard !didSuspendConnections else { return }
        didSuspendConnections = true
        onSuspend()
    }

    private func endBackgroundTaskIfNeeded() {
        let id = backgroundTaskID
        guard id != .invalid else { return }
        backgroundTaskID = .invalid
        driver.endBackgroundTask(id)
    }
}
