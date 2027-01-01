import AdeckHUD
import Foundation
import XCTest

final class KeepAwakeSettingsTests: XCTestCase {
    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "KeepAwakeSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func testDefaultsToEnabledAndMigratesLegacyModes() {
        let fresh = makeIsolatedDefaults()
        XCTAssertTrue(KeepAwakeSettings.isEnabled(defaults: fresh))
        XCTAssertFalse(KeepAwakeSettings.isPreventDisplaySleepEnabled(defaults: fresh))

        let legacyAuto = makeIsolatedDefaults()
        legacyAuto.set("auto", forKey: KeepAwakeSettings.modeKey)
        XCTAssertTrue(KeepAwakeSettings.isEnabled(defaults: legacyAuto))

        let legacyFalse = makeIsolatedDefaults()
        legacyFalse.set(false, forKey: KeepAwakeSettings.legacyAutoWhileAgentsRunningKey)
        XCTAssertFalse(KeepAwakeSettings.isEnabled(defaults: legacyFalse))

        let explicitOff = makeIsolatedDefaults()
        explicitOff.set(KeepAwakeSettings.modeOffValue, forKey: KeepAwakeSettings.modeKey)
        XCTAssertFalse(KeepAwakeSettings.isEnabled(defaults: explicitOff))
    }

    func testSettersPersistAndPostChangeNotification() {
        let defaults = makeIsolatedDefaults()
        var notificationCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: KeepAwakeSettings.didChangeNotification,
            object: defaults,
            queue: nil
        ) { _ in
            notificationCount += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        KeepAwakeSettings.setEnabled(false, defaults: defaults)
        XCTAssertFalse(KeepAwakeSettings.isEnabled(defaults: defaults))
        XCTAssertEqual(defaults.string(forKey: KeepAwakeSettings.modeKey), KeepAwakeSettings.modeOffValue)
        XCTAssertEqual(notificationCount, 1)

        KeepAwakeSettings.setPreventDisplaySleep(true, defaults: defaults)
        XCTAssertTrue(KeepAwakeSettings.isPreventDisplaySleepEnabled(defaults: defaults))
        XCTAssertEqual(notificationCount, 2)

        KeepAwakeSettings.setEnabled(true, defaults: defaults)
        XCTAssertTrue(KeepAwakeSettings.isEnabled(defaults: defaults))
        XCTAssertEqual(defaults.string(forKey: KeepAwakeSettings.modeKey), KeepAwakeSettings.modeOnValue)
        XCTAssertEqual(notificationCount, 3)
    }

    func testParseSleepDisabledFromPmsetOutput() {
        let enabledSample = """
        System-wide power settings:
         SleepDisabled\t\t1
         sleep                1 (sleep prevented by adeck)
         displaysleep         30
        """
        XCTAssertTrue(KeepAwakeSettings.parseSleepDisabled(from: enabledSample))

        let disabledSample = """
        System-wide power settings:
         SleepDisabled        0
         sleep                10
        """
        XCTAssertFalse(KeepAwakeSettings.parseSleepDisabled(from: disabledSample))

        let missingSample = """
        System-wide power settings:
         sleep                10
         displaysleep         15
        """
        XCTAssertFalse(KeepAwakeSettings.parseSleepDisabled(from: missingSample))
    }
}
