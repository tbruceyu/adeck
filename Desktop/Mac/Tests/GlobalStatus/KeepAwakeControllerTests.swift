import AdeckHUD
import Foundation
import Testing
@testable import Adeck

private final class MockKeepAwakeBackend: KeepAwakeAssertionBackend {
    struct ApplyCall: Equatable {
        let kind: KeepAwakeAssertionKind
        let reason: String
    }

    private(set) var appliedCalls: [ApplyCall] = []
    private(set) var releaseCount = 0
    private(set) var currentKind: KeepAwakeAssertionKind = .none

    @discardableResult
    func apply(kind: KeepAwakeAssertionKind, reason: String) -> Bool {
        appliedCalls.append(ApplyCall(kind: kind, reason: reason))
        currentKind = kind
        return true
    }

    func releaseAll() {
        releaseCount += 1
        currentKind = .none
    }
}

private final class MockClosedLidBackend: KeepAwakeClosedLidBackend, @unchecked Sendable {
    var currentValue: Bool = false
    var nextResult: KeepAwakeSettings.NeverSleepApplyResult?
    private(set) var appliedValues: [Bool] = []

    func readNeverSleepEnabled() async -> Bool {
        currentValue
    }

    func applyNeverSleepEnabled(_ enabled: Bool) async -> KeepAwakeSettings.NeverSleepApplyResult {
        appliedValues.append(enabled)
        if let nextResult {
            return nextResult
        }
        currentValue = enabled
        return .succeeded(enabled)
    }
}

@Suite("KeepAwakeController")
@MainActor
struct KeepAwakeControllerTests {
    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "dev.adeck.tests.keepawake.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test("mode defaults to On and On/Off acquire and release system sleep assertion")
    func modeDefaultsToOnAndTogglesAssertion() {
        let backend = MockKeepAwakeBackend()
        let controller = KeepAwakeController(
            backend: backend,
            defaults: makeIsolatedDefaults()
        )

        #expect(KeepAwakeMode.allCases == [.on, .off])
        #expect(controller.mode == .on)
        #expect(controller.isKeepAwakeEnabled)
        #expect(controller.isAwakeActive)
        #expect(controller.reason == .alwaysOn)
        #expect(controller.activeAssertionKind == .idleSystemSleep)
        #expect(backend.currentKind == .idleSystemSleep)

        controller.mode = .off
        #expect(!controller.isKeepAwakeEnabled)
        #expect(!controller.isAwakeActive)
        #expect(controller.reason == .off)
        #expect(controller.activeAssertionKind == .none)
        #expect(backend.currentKind == .none)

        controller.mode = .on
        #expect(controller.isKeepAwakeEnabled)
        #expect(controller.isAwakeActive)
        #expect(controller.reason == .alwaysOn)
        #expect(controller.activeAssertionKind == .idleSystemSleep)
        #expect(backend.currentKind == .idleSystemSleep)
    }

    @Test("toggling preventDisplaySleep upgrades and downgrades active assertion seamlessly")
    func displaySleepModeSwitchesAssertionKind() {
        let backend = MockKeepAwakeBackend()
        let controller = KeepAwakeController(
            backend: backend,
            defaults: makeIsolatedDefaults()
        )

        #expect(backend.currentKind == .idleSystemSleep)

        controller.preventDisplaySleep = true
        #expect(controller.activeAssertionKind == .idleDisplayAndSystem)
        #expect(backend.currentKind == .idleDisplayAndSystem)
        #expect(backend.releaseCount == 0)

        controller.preventDisplaySleep = false
        #expect(controller.activeAssertionKind == .idleSystemSleep)
        #expect(backend.currentKind == .idleSystemSleep)
    }

    @Test("preventDisplaySleep never acquires assertion when mode is off")
    func displaySleepDoesNotActivateWhenOff() {
        let backend = MockKeepAwakeBackend()
        let controller = KeepAwakeController(
            backend: backend,
            defaults: makeIsolatedDefaults()
        )

        controller.mode = .off
        controller.preventDisplaySleep = true

        #expect(!controller.isKeepAwakeEnabled)
        #expect(!controller.isAwakeActive)
        #expect(controller.activeAssertionKind == .none)
        #expect(backend.currentKind == .none)
    }

    @Test("legacy auto mode migrates to On while explicit Off and legacy false stay Off")
    func modePersistenceAndLegacyMigration() {
        let legacyAutoDefaults = makeIsolatedDefaults()
        legacyAutoDefaults.set("auto", forKey: KeepAwakeController.DefaultsKey.mode)

        let migratedAutoBackend = MockKeepAwakeBackend()
        let migratedAuto = KeepAwakeController(
            backend: migratedAutoBackend,
            defaults: legacyAutoDefaults
        )
        #expect(migratedAuto.mode == .on)
        #expect(migratedAuto.isAwakeActive)
        #expect(migratedAutoBackend.currentKind == .idleSystemSleep)

        let legacyFalseDefaults = makeIsolatedDefaults()
        legacyFalseDefaults.set(false, forKey: KeepAwakeController.DefaultsKey.legacyAutoWhileAgentsRunning)

        let migratedOffBackend = MockKeepAwakeBackend()
        let migratedOff = KeepAwakeController(
            backend: migratedOffBackend,
            defaults: legacyFalseDefaults
        )
        #expect(migratedOff.mode == .off)
        #expect(!migratedOff.isAwakeActive)
        #expect(migratedOffBackend.currentKind == .none)

        migratedOff.mode = .on
        let reloadedBackend = MockKeepAwakeBackend()
        let reloaded = KeepAwakeController(
            backend: reloadedBackend,
            defaults: legacyFalseDefaults
        )
        #expect(reloaded.mode == .on)
        #expect(reloaded.isAwakeActive)
        #expect(reloadedBackend.currentKind == .idleSystemSleep)
    }

    @Test("settings updates synchronize controller mode, display sleep, and assertions")
    func settingsSynchronizeBidirectionally() {
        let defaults = makeIsolatedDefaults()
        let backend = MockKeepAwakeBackend()
        let controller = KeepAwakeController(
            backend: backend,
            defaults: defaults
        )

        #expect(controller.mode == .on)
        #expect(backend.currentKind == .idleSystemSleep)

        KeepAwakeSettings.setPreventDisplaySleep(true, defaults: defaults)
        #expect(controller.preventDisplaySleep)
        #expect(backend.currentKind == .idleDisplayAndSystem)

        KeepAwakeSettings.setEnabled(false, defaults: defaults)
        #expect(controller.mode == .off)
        #expect(!controller.isAwakeActive)
        #expect(backend.currentKind == .none)

        KeepAwakeSettings.setEnabled(true, defaults: defaults)
        #expect(controller.mode == .on)
        #expect(controller.isAwakeActive)
        #expect(backend.currentKind == .idleDisplayAndSystem)

        controller.mode = .off
        #expect(!KeepAwakeSettings.isEnabled(defaults: defaults))
    }

    @Test("shutdown synchronously releases all assertions while preserving saved mode")
    func shutdownReleasesEverything() {
        let backend = MockKeepAwakeBackend()
        let defaults = makeIsolatedDefaults()
        let controller = KeepAwakeController(
            backend: backend,
            defaults: defaults
        )

        controller.mode = .on
        #expect(backend.currentKind == .idleSystemSleep)

        controller.shutdown()
        #expect(!controller.isAwakeActive)
        #expect(controller.activeAssertionKind == .none)
        #expect(backend.currentKind == .none)
        #expect(backend.releaseCount >= 1)
        #expect(KeepAwakeSettings.isEnabled(defaults: defaults))
    }

    @Test("closed-lid never sleep toggles via backend, auto-enables Keep Awake, and handles cancellation")
    func closedLidNeverSleepTransitions() async {
        let backend = MockKeepAwakeBackend()
        let closedLid = MockClosedLidBackend()
        let controller = KeepAwakeController(
            backend: backend,
            closedLidBackend: closedLid,
            defaults: makeIsolatedDefaults()
        )
        controller.mode = .off
        #expect(!controller.isAwakeActive)

        controller.setPreventClosedLidSleep(true)
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))

        #expect(closedLid.appliedValues == [true])
        #expect(controller.preventClosedLidSleep)
        #expect(controller.mode == .on)
        #expect(controller.isAwakeActive)
        #expect(controller.closedLidSleepError == nil)

        // User-cancelled authorization preserves real state without recording an error.
        closedLid.nextResult = .cancelled
        controller.setPreventClosedLidSleep(false)
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))

        #expect(controller.preventClosedLidSleep)
        #expect(controller.closedLidSleepError == nil)

        // Failed authorization records an error and reverts to actual system state.
        closedLid.nextResult = .failed("Not authorized")
        controller.setPreventClosedLidSleep(false)
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))

        #expect(controller.preventClosedLidSleep)
        #expect(controller.closedLidSleepError == "Not authorized")

        // Shutdown releases idle assertions without issuing a pmset prompt.
        let callsBeforeShutdown = closedLid.appliedValues.count
        controller.shutdown()
        #expect(closedLid.appliedValues.count == callsBeforeShutdown)
        #expect(backend.currentKind == .none)
    }

    @Test("togglePreventClosedLidSleep requires confirmation only when enabling")
    func closedLidToggleRequiresRiskConfirmationOnlyOnEnable() async {
        let backend = MockKeepAwakeBackend()
        let closedLid = MockClosedLidBackend()
        let controller = KeepAwakeController(
            backend: backend,
            closedLidBackend: closedLid,
            defaults: makeIsolatedDefaults()
        )

        var confirmCallCount = 0
        controller.togglePreventClosedLidSleep {
            confirmCallCount += 1
            return false
        }
        #expect(confirmCallCount == 1)
        #expect(closedLid.appliedValues.isEmpty)
        #expect(!controller.preventClosedLidSleep)

        controller.togglePreventClosedLidSleep {
            confirmCallCount += 1
            return true
        }
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(confirmCallCount == 2)
        #expect(closedLid.appliedValues == [true])
        #expect(controller.preventClosedLidSleep)

        // Turning off is the safe action and must not prompt again.
        controller.togglePreventClosedLidSleep {
            confirmCallCount += 1
            return false
        }
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(confirmCallCount == 2)
        #expect(closedLid.appliedValues == [true, false])
        #expect(!controller.preventClosedLidSleep)
    }

    @Test("selectLevel manages 3-tier transitions cleanly including tearing down disablesleep on Off")
    func selectLevelThreeTierTransitions() async {
        let backend = MockKeepAwakeBackend()
        let closedLid = MockClosedLidBackend()
        let controller = KeepAwakeController(
            backend: backend,
            closedLidBackend: closedLid,
            defaults: makeIsolatedDefaults()
        )

        #expect(KeepAwakeLevel.allCases == [.off, .lidOpen, .lidClosed])
        #expect(controller.effectiveLevel == .lidOpen)

        // Switching to Off from Lid open requires no pmset call.
        controller.selectLevel(.off)
        #expect(controller.effectiveLevel == .off)
        #expect(controller.mode == .off)
        #expect(!controller.isKeepAwakeEnabled)
        #expect(closedLid.appliedValues.isEmpty)

        // Switching to Lid closed requires confirmation.
        var confirmCalls = 0
        controller.selectLevel(.lidClosed, confirmClosedLidEnable: {
            confirmCalls += 1
            return false
        })
        #expect(confirmCalls == 1)
        #expect(controller.effectiveLevel == .off)
        #expect(closedLid.appliedValues.isEmpty)

        controller.selectLevel(.lidClosed, confirmClosedLidEnable: {
            confirmCalls += 1
            return true
        })
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(confirmCalls == 2)
        #expect(controller.effectiveLevel == .lidClosed)
        #expect(controller.preventClosedLidSleep)
        #expect(controller.mode == .on)
        #expect(closedLid.appliedValues == [true])

        // Cancelling admin auth when leaving Lid closed for Off keeps Lid closed intact.
        closedLid.nextResult = .cancelled
        controller.selectLevel(.off)
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(controller.effectiveLevel == .lidClosed)
        #expect(controller.preventClosedLidSleep)
        #expect(controller.mode == .on)

        // Failing admin auth reports error via callback and keeps Lid closed intact.
        closedLid.nextResult = .failed("Authorization denied")
        var reportedError: String?
        controller.selectLevel(.off, onError: { reportedError = $0 })
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(reportedError == "Authorization denied")
        #expect(controller.effectiveLevel == .lidClosed)

        // Succeeding on Off disables pmset disablesleep AND releases Adeck assertions.
        closedLid.nextResult = nil
        controller.selectLevel(.off)
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(controller.effectiveLevel == .off)
        #expect(!controller.preventClosedLidSleep)
        #expect(controller.mode == .off)
        #expect(controller.activeAssertionKind == .none)

        // Upgrading to Lid closed then downgrading to Lid open disables pmset while keeping assertion active.
        controller.selectLevel(.lidClosed, confirmClosedLidEnable: { true })
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(controller.effectiveLevel == .lidClosed)

        controller.selectLevel(.lidOpen)
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(controller.effectiveLevel == .lidOpen)
        #expect(!controller.preventClosedLidSleep)
        #expect(controller.mode == .on)
        #expect(controller.activeAssertionKind == .idleSystemSleep)
    }
}
