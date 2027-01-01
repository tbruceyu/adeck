import XCTest
@testable import Adeck

final class MobileDeviceIdentityTests: XCTestCase {
    func testPhysicalDeviceWithGenericNameFallsBackToMarketingModel() {
        XCTAssertEqual(
            MobileDeviceIdentity.resolveDisplayName(
                uiDeviceName: "iPhone",
                machineIdentifier: "iPhone18,1",
                isSimulator: false
            ),
            "iPhone 17 Pro"
        )
        XCTAssertEqual(
            MobileDeviceIdentity.resolveDisplayName(
                uiDeviceName: "iPhone",
                machineIdentifier: "iPhone18,2",
                isSimulator: false
            ),
            "iPhone 17 Pro Max"
        )
        XCTAssertEqual(
            MobileDeviceIdentity.resolveDisplayName(
                uiDeviceName: "iPhone",
                machineIdentifier: "iPhone18,4",
                isSimulator: false
            ),
            "iPhone Air"
        )
        XCTAssertEqual(
            MobileDeviceIdentity.resolveDisplayName(
                uiDeviceName: "iPhone",
                machineIdentifier: "iPhone17,5",
                isSimulator: false
            ),
            "iPhone 16e"
        )
    }

    func testPhysicalDevicePreservesUserAssignedNameWhenAvailable() {
        XCTAssertEqual(
            MobileDeviceIdentity.resolveDisplayName(
                uiDeviceName: "Alice's iPhone",
                machineIdentifier: "iPhone18,1",
                isSimulator: false
            ),
            "Alice's iPhone"
        )
    }

    func testPhysicalDeviceWithFutureUnmappedModelUsesIdentifierFallback() {
        XCTAssertEqual(
            MobileDeviceIdentity.resolveDisplayName(
                uiDeviceName: "iPhone",
                machineIdentifier: "iPhone20,1",
                isSimulator: false
            ),
            "iPhone (iPhone20,1)"
        )
        XCTAssertEqual(
            MobileDeviceIdentity.resolveDisplayName(
                uiDeviceName: "iPad",
                machineIdentifier: "iPad99,1",
                isSimulator: false
            ),
            "iPad (iPad99,1)"
        )
    }

    func testSimulatorAppendsSimulatorTagWithoutDuplicating() {
        XCTAssertEqual(
            MobileDeviceIdentity.resolveDisplayName(
                uiDeviceName: "iPhone 17 Pro",
                machineIdentifier: "iPhone18,1",
                isSimulator: true
            ),
            "iPhone 17 Pro (Simulator)"
        )
        XCTAssertEqual(
            MobileDeviceIdentity.resolveDisplayName(
                uiDeviceName: "iPhone",
                machineIdentifier: "iPhone17,1",
                isSimulator: true
            ),
            "iPhone 16 Pro (Simulator)"
        )
        XCTAssertEqual(
            MobileDeviceIdentity.resolveDisplayName(
                uiDeviceName: "iPhone 17 Pro (Simulator)",
                machineIdentifier: "iPhone18,1",
                isSimulator: true
            ),
            "iPhone 17 Pro (Simulator)"
        )
    }

    func testLongDeviceNameIsClampedToServerLimit() {
        let oversized = String(repeating: "A", count: 200)
        let resolved = MobileDeviceIdentity.resolveDisplayName(
            uiDeviceName: oversized,
            machineIdentifier: "iPhone18,1",
            isSimulator: false
        )
        XCTAssertEqual(resolved.count, MobileDeviceIdentity.maxDeviceNameLength)
    }
}
