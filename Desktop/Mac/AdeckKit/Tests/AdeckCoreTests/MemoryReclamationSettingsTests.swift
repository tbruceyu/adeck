import XCTest
@testable import AdeckHUD

final class MemoryReclamationSettingsTests: XCTestCase {
    private let gb: UInt64 = 1024 * 1024 * 1024

    func testRecommendedThresholdScalesWithPhysicalMemory() {
        XCTAssertEqual(MemoryReclamationSettings.recommendedThresholdMB(physicalMemoryBytes: 8 * gb), 512)
        XCTAssertEqual(MemoryReclamationSettings.recommendedThresholdMB(physicalMemoryBytes: 16 * gb), 512)
        XCTAssertEqual(MemoryReclamationSettings.recommendedThresholdMB(physicalMemoryBytes: 24 * gb), 1_024)
        XCTAssertEqual(MemoryReclamationSettings.recommendedThresholdMB(physicalMemoryBytes: 32 * gb), 1_024)
        XCTAssertEqual(MemoryReclamationSettings.recommendedThresholdMB(physicalMemoryBytes: 48 * gb), 1_536)
        XCTAssertEqual(MemoryReclamationSettings.recommendedThresholdMB(physicalMemoryBytes: 64 * gb), 2_048)
        XCTAssertEqual(MemoryReclamationSettings.recommendedThresholdMB(physicalMemoryBytes: 96 * gb), 3_072)
        XCTAssertEqual(MemoryReclamationSettings.recommendedThresholdMB(physicalMemoryBytes: 128 * gb), 4_096)
        XCTAssertEqual(MemoryReclamationSettings.recommendedThresholdMB(physicalMemoryBytes: 512 * gb), 10_240)
    }

    func testStepOptionsSpan512MBTo10GBIn512MBSteps() {
        let steps = MemoryReclamationSettings.stepOptionsMB
        XCTAssertEqual(steps.first, 512)
        XCTAssertEqual(steps.last, 10_240)
        XCTAssertEqual(steps.count, 20)
        for index in 1..<steps.count {
            XCTAssertEqual(steps[index] - steps[index - 1], 512)
        }
    }

    func testConfiguredAndEffectiveThresholdsHandleAutoDisabledAndCustomSteps() throws {
        let suite = "MemoryReclamationSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Missing value defaults to Auto (-1) and resolves from hardware RAM.
        XCTAssertEqual(
            MemoryReclamationSettings.configuredSettingMB(defaults: defaults),
            MemoryReclamationSettings.autoSentinelMB
        )
        XCTAssertEqual(
            MemoryReclamationSettings.effectiveThresholdMB(defaults: defaults, physicalMemoryBytes: 48 * gb),
            1_536
        )
        XCTAssertEqual(
            MemoryReclamationSettings.effectiveHardThresholdMB(defaults: defaults, physicalMemoryBytes: 48 * gb),
            2_304
        )

        // 0 disables threshold-based reclamation.
        defaults.set(0, forKey: MemoryReclamationSettings.thresholdMBKey)
        XCTAssertEqual(MemoryReclamationSettings.effectiveThresholdMB(defaults: defaults), 0)
        XCTAssertEqual(MemoryReclamationSettings.effectiveHardThresholdMB(defaults: defaults), 0)

        // Custom values snap to 512 MB steps and clamp to [512, 10240].
        defaults.set(1_024, forKey: MemoryReclamationSettings.thresholdMBKey)
        XCTAssertEqual(MemoryReclamationSettings.effectiveThresholdMB(defaults: defaults), 1_024)
        XCTAssertEqual(MemoryReclamationSettings.effectiveHardThresholdMB(defaults: defaults), 1_536)

        defaults.set(99_999, forKey: MemoryReclamationSettings.thresholdMBKey)
        XCTAssertEqual(MemoryReclamationSettings.effectiveThresholdMB(defaults: defaults), 10_240)
    }

    func testFormatMBProducesReadableLabels() {
        XCTAssertEqual(MemoryReclamationSettings.formatMB(512), "512 MB")
        XCTAssertEqual(MemoryReclamationSettings.formatMB(1_024), "1 GB")
        XCTAssertEqual(MemoryReclamationSettings.formatMB(1_536), "1.5 GB")
        XCTAssertEqual(MemoryReclamationSettings.formatMB(10_240), "10 GB")
    }
}
