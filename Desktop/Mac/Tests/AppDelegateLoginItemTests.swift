import AppKit
import Testing
@testable import Adeck

@Suite
struct AppDelegateLoginItemTests {
    @Test func detectsDedicatedLoginItemParameter() {
        let event = openApplicationEvent()
        event.setParam(
            NSAppleEventDescriptor(boolean: true),
            forKeyword: keyAELaunchedAsLogInItem
        )

        #expect(AppDelegate.isLoginItemLaunch(event, environment: [:]))
    }

    @Test func detectsLoginItemAttribute() {
        let event = openApplicationEvent()
        event.setAttribute(
            NSAppleEventDescriptor(boolean: true),
            forKeyword: keyAELaunchedAsLogInItem
        )

        #expect(AppDelegate.isLoginItemLaunch(event, environment: [:]))
    }

    @Test func detectsLoginItemEnumPayload() {
        let event = openApplicationEvent()
        event.setParam(
            NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)),
            forKeyword: keyAEPropData
        )

        #expect(AppDelegate.isLoginItemLaunch(event, environment: [:]))
    }

    @Test func detectsServiceItemEnumPayload() {
        let event = openApplicationEvent()
        event.setParam(
            NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsServiceItem)),
            forKeyword: keyAEPropData
        )

        #expect(AppDelegate.isLoginItemLaunch(event, environment: [:]))
    }

    @Test func detectsSystemRestoreRelaunchOnlyWhenLaunchAtLoginEnabled() {
        let event = openApplicationEvent()
        event.setParam(
            NSAppleEventDescriptor(enumCode: OSType(kAEYes)),
            forKeyword: keyAERestoreAppState
        )

        #expect(
            AppDelegate.isLoginItemLaunch(
                event,
                environment: [:],
                launchAtLoginEnabled: true
            )
        )
        #expect(
            !AppDelegate.isLoginItemLaunch(
                event,
                environment: [:],
                launchAtLoginEnabled: false
            )
        )
    }

    @Test func plannedRelaunchHandoverOverridesLoginDetection() {
        let event = openApplicationEvent()
        event.setParam(
            NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)),
            forKeyword: keyAEPropData
        )

        #expect(
            !AppDelegate.isLoginItemLaunch(
                event,
                environment: [:],
                launchAtLoginEnabled: true,
                hasPlannedRelaunchHandover: true
            )
        )
    }

    @Test func detectsExplicitBackgroundEnvironmentVariable() {
        #expect(
            AppDelegate.isLoginItemLaunch(
                nil,
                environment: ["ADECK_LAUNCH_BACKGROUND": "1"]
            )
        )
        #expect(
            AppDelegate.isLoginItemLaunch(
                openApplicationEvent(),
                environment: ["ADECK_LAUNCH_BACKGROUND": "true"]
            )
        )
        #expect(
            !AppDelegate.isLoginItemLaunch(
                openApplicationEvent(),
                environment: ["ADECK_LAUNCH_BACKGROUND": "0"]
            )
        )
    }

    @Test func rejectsOrdinaryApplicationLaunch() {
        #expect(!AppDelegate.isLoginItemLaunch(openApplicationEvent(), environment: [:]))
    }

    @Test func rejectsMarkerOnUnrelatedEvent() {
        let event = NSAppleEventDescriptor(
            eventClass: kCoreEventClass,
            eventID: kAEQuitApplication,
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(
            NSAppleEventDescriptor(boolean: true),
            forKeyword: keyAELaunchedAsLogInItem
        )

        #expect(!AppDelegate.isLoginItemLaunch(event, environment: [:]))
    }

    @Test func detectsUnitTestHostFromEnvironmentOrLoadedXCTest() {
        #expect(
            AppDelegate.isUnitTestHost(
                environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"],
                hasXCTestClass: false
            )
        )
        #expect(
            AppDelegate.isUnitTestHost(
                environment: ["XCTestBundlePath": "/tmp/AdeckTests.xctest"],
                hasXCTestClass: false
            )
        )
        #expect(
            AppDelegate.isUnitTestHost(
                environment: [:],
                hasXCTestClass: true
            )
        )
        #expect(
            !AppDelegate.isUnitTestHost(
                environment: [:],
                hasXCTestClass: false
            )
        )
        #expect(
            !AppDelegate.isUnitTestHost(
                environment: [
                    "XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration",
                    "ADECK_DISABLE_HEADLESS_TEST_HOST": "1",
                ],
                hasXCTestClass: true
            )
        )
    }

    @Test
    @MainActor
    func activeUnitTestHostStaysSilentWithoutDockIconOrDefaultWindow() throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        #expect(delegate.isRunningUnitTests)
        #expect(delegate.shouldSkipNativeWindowRestoration)
        #expect(NSApp.activationPolicy() == .accessory)
        #expect(TerminalController.all.isEmpty)
    }

    private func openApplicationEvent() -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(
            eventClass: kCoreEventClass,
            eventID: kAEOpenApplication,
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
    }
}
