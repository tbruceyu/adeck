import Foundation
import OSLog

/// Guards against startup crash loops during automatic session/agent restoration.
///
/// If a previous restored launch died before reaching the stability window (and
/// did not record a clean shutdown), this guard increments a consecutive crash
/// counter. Once the threshold is reached, the app still restores windows and
/// scrollback, but suppresses automatic command injection and AdeckDaemon
/// coordinator auto-wakes so a faulty session cannot trap the user in a crash loop.
@MainActor
final class RecoveryCrashLoopGuard {
    static let shared = RecoveryCrashLoopGuard()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "RecoveryCrashLoopGuard"
    )

    static let pendingLaunchIDKey = "adeck.restore.pendingLaunchID"
    static let consecutiveCrashCountKey = "adeck.restore.consecutiveCrashCount"
    static let autoResumeAgentsOnRelaunchKey = "adeck.restore.autoResumeAgentsOnRelaunch"
    static let crashLoopThreshold = 2

    struct LaunchSafetyDecision: Equatable, Sendable {
        let consecutiveCrashCount: Int
        let allowAutoContinue: Bool
        let suppressedDueToCrashLoop: Bool
    }

    private let defaults: UserDefaults
    private var currentLaunchID: String?
    private var stabilityTask: Task<Void, Never>?

    private(set) var lastDecision = LaunchSafetyDecision(
        consecutiveCrashCount: 0,
        allowAutoContinue: true,
        suppressedDueToCrashLoop: false
    )

    var allowAutoContinue: Bool {
        lastDecision.allowAutoContinue
    }

    var isAutoResumeAgentsEnabled: Bool {
        get {
            if defaults.object(forKey: Self.autoResumeAgentsOnRelaunchKey) == nil {
                return true
            }
            return defaults.bool(forKey: Self.autoResumeAgentsOnRelaunchKey)
        }
        set {
            defaults.set(newValue, forKey: Self.autoResumeAgentsOnRelaunchKey)
        }
    }

    init(defaults: UserDefaults = .ghostty) {
        self.defaults = defaults
    }

    /// Record the start of a launch and determine whether automatic resume and
    /// AdeckDaemon continuation should be enabled for this run.
    @discardableResult
    func beginLaunch() -> LaunchSafetyDecision {
        var crashCount = defaults.integer(forKey: Self.consecutiveCrashCountKey)
        if let previousPendingID = defaults.string(forKey: Self.pendingLaunchIDKey),
           !previousPendingID.isEmpty {
            crashCount += 1
            defaults.set(crashCount, forKey: Self.consecutiveCrashCountKey)
            Self.logger.warning(
                "Previous launch (\(previousPendingID, privacy: .public)) did not stabilize; consecutive restore crashes = \(crashCount, privacy: .public)"
            )
        } else {
            crashCount = 0
            defaults.set(0, forKey: Self.consecutiveCrashCountKey)
        }

        let launchID = UUID().uuidString
        currentLaunchID = launchID
        defaults.set(launchID, forKey: Self.pendingLaunchIDKey)
        defaults.synchronize()

        let suppressed = crashCount >= Self.crashLoopThreshold
        let decision = LaunchSafetyDecision(
            consecutiveCrashCount: crashCount,
            allowAutoContinue: !suppressed,
            suppressedDueToCrashLoop: suppressed
        )
        lastDecision = decision
        if suppressed {
            Self.logger.error(
                "Crash-loop guard tripped (\(crashCount, privacy: .public) consecutive crashes); suppressing auto-resume and auto-wake for this launch"
            )
        }
        return decision
    }

    /// Schedule clearing the pending launch marker after the app stays healthy
    /// for `delaySeconds`.
    func scheduleStabilityClear(after delaySeconds: TimeInterval = 10) {
        stabilityTask?.cancel()
        let expectedID = currentLaunchID
        let nanoseconds = UInt64(max(0, delaySeconds) * 1_000_000_000)
        stabilityTask = Task { @MainActor [weak self] in
            if nanoseconds > 0 {
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
            guard !Task.isCancelled, let self else { return }
            guard self.currentLaunchID == expectedID else { return }
            self.markLaunchStable()
        }
    }

    /// Mark the current launch as stable and reset the consecutive crash counter.
    func markLaunchStable() {
        stabilityTask?.cancel()
        stabilityTask = nil
        defaults.removeObject(forKey: Self.pendingLaunchIDKey)
        defaults.set(0, forKey: Self.consecutiveCrashCountKey)
    }

    /// Mark a clean shutdown so a fast intentional quit/update restart is never
    /// misclassified as an unstable crash on the next launch.
    func markCleanShutdown() {
        stabilityTask?.cancel()
        stabilityTask = nil
        defaults.removeObject(forKey: Self.pendingLaunchIDKey)
        defaults.synchronize()
    }
}
