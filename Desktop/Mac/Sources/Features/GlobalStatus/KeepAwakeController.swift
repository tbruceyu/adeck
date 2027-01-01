#if os(macOS)
import AdeckHUD
import Foundation
import IOKit.pwr_mgt
import OSLog

/// Hardware sleep assertion level currently held by Adeck.
enum KeepAwakeAssertionKind: Equatable, Sendable {
    case none
    case idleSystemSleep
    case idleDisplayAndSystem
}

/// User-selected sleep-prevention mode persisted in Adeck settings (`On` or `Off`).
enum KeepAwakeMode: String, CaseIterable, Identifiable, Sendable {
    case on
    case off

    var id: String { rawValue }
}

/// Mutually-exclusive sleep-prevention tier presented in UI menus and Settings:
/// - `off`: normal macOS sleep (releases Adeck assertions and disables system `disablesleep` if active)
/// - `lidOpen`: prevent idle system sleep while the lid is open (display can still sleep)
/// - `lidClosed`: system-wide never-sleep (`pmset -a disablesleep 1`) so the Mac stays awake with the lid closed
enum KeepAwakeLevel: String, CaseIterable, Identifiable, Sendable {
    case off
    case lidOpen
    case lidClosed

    var id: String { rawValue }

    var menuTitle: String {
        switch self {
        case .off:
            return String(localized: "keepAwake.level.off", defaultValue: "Off")
        case .lidOpen:
            return String(localized: "keepAwake.level.lidOpen", defaultValue: "Lid open")
        case .lidClosed:
            return String(localized: "keepAwake.level.lidClosed", defaultValue: "Lid closed")
        }
    }

    var menuDescription: String {
        switch self {
        case .off:
            return String(localized: "Allow macOS to sleep normally")
        case .lidOpen:
            return String(localized: "Stay awake while lid is open; display can turn off")
        case .lidClosed:
            return String(localized: "System-wide (admin required); turn off before putting Mac in a bag")
        }
    }
}

/// Explains why Keep Awake is currently active or off.
enum KeepAwakeReason: Equatable, Sendable {
    case off
    case alwaysOn

    var isActive: Bool {
        switch self {
        case .alwaysOn:
            return true
        case .off:
            return false
        }
    }
}

/// Abstraction over macOS closed-lid never-sleep (`pmset -a disablesleep 1|0`)
/// so `KeepAwakeController` can be verified deterministically in unit tests.
protocol KeepAwakeClosedLidBackend: Sendable {
    func readNeverSleepEnabled() async -> Bool
    func applyNeverSleepEnabled(_ enabled: Bool) async -> KeepAwakeSettings.NeverSleepApplyResult
}

/// Production backend reading `pmset -g` and applying `pmset -a disablesleep`
/// via passwordless sudo or the native macOS administrator authorization prompt.
struct SystemKeepAwakeClosedLidBackend: KeepAwakeClosedLidBackend {
    func readNeverSleepEnabled() async -> Bool {
        await Task.detached(priority: .utility) {
            KeepAwakeSettings.readSystemNeverSleepEnabled()
        }.value
    }

    func applyNeverSleepEnabled(_ enabled: Bool) async -> KeepAwakeSettings.NeverSleepApplyResult {
        await Task.detached(priority: .userInitiated) {
            KeepAwakeSettings.setSystemNeverSleepEnabled(enabled)
        }.value
    }
}

/// Abstraction over macOS power-management assertions so `KeepAwakeController`
/// transitions and teardown can be verified deterministically in unit tests.
protocol KeepAwakeAssertionBackend: AnyObject {
    @discardableResult
    func apply(kind: KeepAwakeAssertionKind, reason: String) -> Bool
    func releaseAll()
}

/// Production backend combining `IOKit.pwr_mgt` (`pmset -g assertions`) and
/// `ProcessInfo` activity tokens (preventing App Nap timer coalescing).
final class SystemKeepAwakeBackend: KeepAwakeAssertionBackend {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "keep-awake"
    )

    private var currentKind: KeepAwakeAssertionKind = .none
    private var assertionID: IOPMAssertionID = 0
    private var hasAssertion = false
    private var activityToken: NSObjectProtocol?

    deinit {
        releaseAll()
    }

    @discardableResult
    func apply(kind: KeepAwakeAssertionKind, reason: String) -> Bool {
        guard kind != currentKind else { return true }

        guard kind != .none else {
            releaseAll()
            return true
        }

        let assertionType: CFString = switch kind {
        case .none:
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString
        case .idleSystemSleep:
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString
        case .idleDisplayAndSystem:
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString
        }

        // Acquire the replacement assertion and ProcessInfo activity BEFORE
        // releasing the previous ones so switching between system-sleep and
        // display-sleep prevention leaves zero sleep gap.
        var newAssertionID: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            assertionType,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &newAssertionID
        )

        // Hold App Nap / automatic-termination protection via ProcessInfo while
        // delegating the hardware sleep assertion exclusively to
        // `IOPMAssertionCreateWithName` above so macOS does not register a
        // duplicate `PreventUserIdleSystemSleep` assertion.
        let activityOptions: ProcessInfo.ActivityOptions = [
            .userInitiated,
            .automaticTerminationDisabled,
        ]
        let newToken = ProcessInfo.processInfo.beginActivity(
            options: activityOptions,
            reason: reason
        )

        let previousHasAssertion = hasAssertion
        let previousAssertionID = assertionID
        let previousToken = activityToken

        if status == kIOReturnSuccess {
            assertionID = newAssertionID
            hasAssertion = true
        } else {
            Self.logger.error("IOPMAssertionCreateWithName failed with status \(status, privacy: .public)")
            assertionID = 0
            hasAssertion = false
        }
        activityToken = newToken
        currentKind = kind

        if previousHasAssertion {
            IOPMAssertionRelease(previousAssertionID)
        }
        if let previousToken {
            ProcessInfo.processInfo.endActivity(previousToken)
        }

        return status == kIOReturnSuccess
    }

    func releaseAll() {
        if hasAssertion {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
            hasAssertion = false
        }
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
        currentKind = .none
    }
}

/// Manages system and optional display sleep prevention (`On` / `Off`),
/// defaulting to `On` so Remote Control remains continuously reachable.
@MainActor
final class KeepAwakeController: ObservableObject {
    enum DefaultsKey {
        static let mode = KeepAwakeSettings.modeKey
        static let legacyAutoWhileAgentsRunning = KeepAwakeSettings.legacyAutoWhileAgentsRunningKey
        static let preventDisplaySleep = KeepAwakeSettings.preventDisplaySleepKey
    }

    /// Selected Keep Awake mode (`on` or `off`). Persisted across launches and
    /// defaults to `.on` so Remote Control can stay connected continuously.
    @Published var mode: KeepAwakeMode {
        didSet {
            guard mode != oldValue else { return }
            if !isSyncingFromDefaults {
                KeepAwakeSettings.setEnabled(mode == .on, defaults: defaults)
            }
            reconcileAssertion()
        }
    }

    @Published var preventDisplaySleep: Bool {
        didSet {
            guard preventDisplaySleep != oldValue else { return }
            if !isSyncingFromDefaults {
                KeepAwakeSettings.setPreventDisplaySleep(preventDisplaySleep, defaults: defaults)
            }
            reconcileAssertion()
        }
    }

    @Published private(set) var activeAssertionKind: KeepAwakeAssertionKind = .none
    @Published private(set) var preventClosedLidSleep: Bool = false
    @Published private(set) var isUpdatingClosedLidSleep: Bool = false
    @Published var closedLidSleepError: String?

    private let backend: KeepAwakeAssertionBackend
    private let closedLidBackend: KeepAwakeClosedLidBackend
    private let defaults: UserDefaults
    private var isSyncingFromDefaults = false
    private var started = false
    private var isShutDown = false
    private var closedLidRefreshTask: Task<Void, Never>?
    private var closedLidApplyTask: Task<Void, Never>?
    nonisolated(unsafe) private var defaultsObserver: NSObjectProtocol?

    init(
        backend: KeepAwakeAssertionBackend = SystemKeepAwakeBackend(),
        closedLidBackend: KeepAwakeClosedLidBackend = SystemKeepAwakeClosedLidBackend(),
        defaults: UserDefaults = .ghostty
    ) {
        self.backend = backend
        self.closedLidBackend = closedLidBackend
        self.defaults = defaults
        self.mode = KeepAwakeSettings.isEnabled(defaults: defaults) ? .on : .off
        self.preventDisplaySleep = KeepAwakeSettings.isPreventDisplaySleepEnabled(defaults: defaults)

        defaultsObserver = NotificationCenter.default.addObserver(
            forName: KeepAwakeSettings.didChangeNotification,
            object: defaults,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.syncFromDefaults()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.syncFromDefaults()
                }
            }
        }

        reconcileAssertion()
    }

    deinit {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    /// Effective 3-tier Keep Awake level combining `mode` and live system `disablesleep`.
    var effectiveLevel: KeepAwakeLevel {
        if preventClosedLidSleep {
            return .lidClosed
        }
        return mode == .on ? .lidOpen : .off
    }

    /// True whenever Keep Awake is active in either lid-open or lid-closed mode,
    /// gating sub-options like `Keep display on`.
    var isKeepAwakeEnabled: Bool {
        effectiveLevel != .off
    }

    var reason: KeepAwakeReason {
        switch effectiveLevel {
        case .off:
            return .off
        case .lidOpen, .lidClosed:
            return .alwaysOn
        }
    }

    var isAwakeActive: Bool {
        !isShutDown && effectiveLevel != .off
    }

    var statusSummary: String {
        switch effectiveLevel {
        case .off:
            return String(localized: "keepAwake.status.off", defaultValue: "Off")
        case .lidOpen:
            return preventDisplaySleep
                ? String(localized: "Lid open · Display on")
                : String(localized: "keepAwake.level.lidOpen", defaultValue: "Lid open")
        case .lidClosed:
            return preventDisplaySleep
                ? String(localized: "Lid closed · Display on")
                : String(localized: "keepAwake.level.lidClosed", defaultValue: "Lid closed")
        }
    }

    var menuHeaderStatus: String {
        statusSummary
    }

    var capsuleTooltip: String {
        switch effectiveLevel {
        case .off:
            return String(localized: "Keep Awake: Off")
        case .lidOpen:
            return preventDisplaySleep
                ? String(localized: "Keep Awake: Lid open · Display on")
                : String(localized: "Keep Awake: Lid open")
        case .lidClosed:
            return preventDisplaySleep
                ? String(localized: "Keep Awake: Lid closed · Display on")
                : String(localized: "Keep Awake: Lid closed")
        }
    }

    func start() {
        guard !started else { return }
        started = true
        isShutDown = false
        syncFromDefaults()
        reconcileAssertion()
        refreshClosedLidSleepState()
    }

    func shutdown() {
        started = false
        isShutDown = true
        closedLidRefreshTask?.cancel()
        closedLidRefreshTask = nil
        closedLidApplyTask?.cancel()
        closedLidApplyTask = nil
        activeAssertionKind = .none
        backend.releaseAll()
    }

    /// Reads the live macOS `pmset -g` `SleepDisabled` state off the main thread.
    func refreshClosedLidSleepState() {
        guard !isShutDown, !isUpdatingClosedLidSleep else { return }
        closedLidRefreshTask?.cancel()
        let closedLidBackend = self.closedLidBackend
        closedLidRefreshTask = Task { @MainActor [weak self] in
            let enabled = await closedLidBackend.readNeverSleepEnabled()
            guard !Task.isCancelled, let self, !self.isShutDown, !self.isUpdatingClosedLidSleep else {
                return
            }
            if self.preventClosedLidSleep != enabled {
                self.preventClosedLidSleep = enabled
                self.reconcileAssertion()
            }
        }
    }

    /// Transitions to one of the 3 mutually-exclusive Keep Awake levels.
    /// Enabling `.lidClosed` prompts for thermal/battery risk confirmation and
    /// admin authorization; leaving `.lidClosed` (to `.lidOpen` or `.off`)
    /// disables system `disablesleep` first so `.off` genuinely allows normal sleep.
    func selectLevel(
        _ target: KeepAwakeLevel,
        confirmClosedLidEnable: @MainActor () -> Bool = { KeepAwakeSettings.confirmEnableNeverSleep() },
        onError: (@MainActor (String) -> Void)? = nil
    ) {
        guard !isShutDown, !isUpdatingClosedLidSleep else { return }
        guard target != effectiveLevel else { return }

        switch target {
        case .off:
            if preventClosedLidSleep {
                setPreventClosedLidSleep(false, modeOnSuccess: .off, onError: onError)
            } else {
                mode = .off
            }
        case .lidOpen:
            if preventClosedLidSleep {
                setPreventClosedLidSleep(false, modeOnSuccess: .on, onError: onError)
            } else {
                mode = .on
            }
        case .lidClosed:
            guard confirmClosedLidEnable() else { return }
            setPreventClosedLidSleep(true, modeOnSuccess: .on, onError: onError)
        }
    }

    /// User-initiated toggle for closed-lid never-sleep (`pmset -a disablesleep 1|0`).
    /// Prompts with a thermal/battery risk and root-privilege confirmation dialog
    /// before enabling; disabling applies directly without an extra warning.
    func togglePreventClosedLidSleep(
        confirmEnable: @MainActor () -> Bool = { KeepAwakeSettings.confirmEnableNeverSleep() }
    ) {
        let nextEnabled = !preventClosedLidSleep
        if nextEnabled {
            guard confirmEnable() else { return }
        }
        setPreventClosedLidSleep(nextEnabled)
    }

    /// Enables or disables closed-lid never-sleep (`pmset -a disablesleep 1|0`).
    func setPreventClosedLidSleep(
        _ enabled: Bool,
        modeOnSuccess: KeepAwakeMode? = nil,
        onError: (@MainActor (String) -> Void)? = nil
    ) {
        guard !isShutDown, !isUpdatingClosedLidSleep else { return }
        closedLidRefreshTask?.cancel()
        closedLidApplyTask?.cancel()
        closedLidSleepError = nil
        isUpdatingClosedLidSleep = true

        let closedLidBackend = self.closedLidBackend
        closedLidApplyTask = Task { @MainActor [weak self] in
            let result = await closedLidBackend.applyNeverSleepEnabled(enabled)
            guard !Task.isCancelled, let self else { return }
            self.isUpdatingClosedLidSleep = false

            switch result {
            case .succeeded(let actual):
                self.preventClosedLidSleep = actual
                self.closedLidSleepError = nil
                if let modeOnSuccess {
                    if self.mode != modeOnSuccess {
                        self.mode = modeOnSuccess
                    }
                } else if actual && self.mode == .off {
                    self.mode = .on
                }
                self.reconcileAssertion()
            case .cancelled:
                self.closedLidSleepError = nil
                self.refreshClosedLidSleepState()
            case .failed(let message):
                self.closedLidSleepError = message
                self.refreshClosedLidSleepState()
                onError?(message)
            }
        }
    }

    private func syncFromDefaults() {
        let updatedMode: KeepAwakeMode = KeepAwakeSettings.isEnabled(defaults: defaults) ? .on : .off
        let updatedPreventDisplaySleep = KeepAwakeSettings.isPreventDisplaySleepEnabled(defaults: defaults)

        isSyncingFromDefaults = true
        defer { isSyncingFromDefaults = false }

        if mode != updatedMode {
            mode = updatedMode
        }
        if preventDisplaySleep != updatedPreventDisplaySleep {
            preventDisplaySleep = updatedPreventDisplaySleep
        }
        if started {
            refreshClosedLidSleepState()
        }
    }

    private func reconcileAssertion() {
        guard !isShutDown else {
            if activeAssertionKind != .none {
                backend.releaseAll()
                activeAssertionKind = .none
            }
            return
        }

        let targetKind: KeepAwakeAssertionKind
        if !reason.isActive {
            targetKind = .none
        } else if preventDisplaySleep {
            targetKind = .idleDisplayAndSystem
        } else {
            targetKind = .idleSystemSleep
        }

        if targetKind == .none {
            if activeAssertionKind != .none {
                backend.releaseAll()
                activeAssertionKind = .none
            }
            return
        }

        backend.apply(kind: targetKind, reason: assertionReasonText())
        activeAssertionKind = targetKind
    }

    private func assertionReasonText() -> String {
        switch reason {
        case .off:
            return "Adeck Keep Awake"
        case .alwaysOn:
            return "Adeck Keep Awake (On)"
        }
    }
}
#endif
