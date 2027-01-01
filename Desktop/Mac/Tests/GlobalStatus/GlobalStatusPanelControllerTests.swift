import CoreGraphics
import Testing
@testable import Adeck

@Suite("GlobalStatusPanelController")
@MainActor
struct GlobalStatusPanelControllerTests {
    @Test("clicking Keep Awake segment routes to keepAwake")
    func clickingKeepAwakeRoutesToKeepAwake() {
        let action = GlobalStatusPanelController.resolveOpenPanelCapsuleClick(
            pointX: 112,
            capsuleMinX: 100,
            keepAwakeMaxX: 126,
            quotaMaxX: 170,
            resourcesMinX: 176,
            activeTab: .quota
        )
        #expect(action == .keepAwake)
    }

    @Test("clicking Resources segment while Quota tab is active switches to Resources")
    func clickingResourcesSwitchesFromQuota() {
        let action = GlobalStatusPanelController.resolveOpenPanelCapsuleClick(
            pointX: 195,
            capsuleMinX: 100,
            keepAwakeMaxX: 126,
            quotaMaxX: 170,
            resourcesMinX: 176,
            activeTab: .quota
        )
        #expect(action == .selectTab(.resources))
    }

    @Test("clicking Quota segment while Resources tab is active switches to Quota")
    func clickingQuotaSwitchesFromResources() {
        let action = GlobalStatusPanelController.resolveOpenPanelCapsuleClick(
            pointX: 148,
            capsuleMinX: 100,
            keepAwakeMaxX: 126,
            quotaMaxX: 170,
            resourcesMinX: 176,
            activeTab: .resources
        )
        #expect(action == .selectTab(.quota))
    }

    @Test("clicking the already-active segment dismisses the panel")
    func clickingActiveSegmentDismisses() {
        let quotaDismiss = GlobalStatusPanelController.resolveOpenPanelCapsuleClick(
            pointX: 148,
            capsuleMinX: 100,
            keepAwakeMaxX: 126,
            quotaMaxX: 170,
            resourcesMinX: 176,
            activeTab: .quota
        )
        #expect(quotaDismiss == .dismiss)

        let resourcesDismiss = GlobalStatusPanelController.resolveOpenPanelCapsuleClick(
            pointX: 195,
            capsuleMinX: 100,
            keepAwakeMaxX: 126,
            quotaMaxX: 170,
            resourcesMinX: 176,
            activeTab: .resources
        )
        #expect(resourcesDismiss == .dismiss)
    }

    @Test("midpoint between Quota and Resources splits clicks deterministically")
    func midpointBetweenSegmentsSplitsCleanly() {
        let leftOfMidpoint = GlobalStatusPanelController.resolveOpenPanelCapsuleClick(
            pointX: 173,
            capsuleMinX: 100,
            keepAwakeMaxX: 126,
            quotaMaxX: 170,
            resourcesMinX: 176,
            activeTab: .resources
        )
        #expect(leftOfMidpoint == .selectTab(.quota))

        let rightOfMidpoint = GlobalStatusPanelController.resolveOpenPanelCapsuleClick(
            pointX: 173.5,
            capsuleMinX: 100,
            keepAwakeMaxX: 126,
            quotaMaxX: 170,
            resourcesMinX: 176,
            activeTab: .quota
        )
        #expect(rightOfMidpoint == .selectTab(.resources))
    }

    @Test("when Quota segment is hidden, status clicks target Resources")
    func hiddenQuotaSegmentTargetsResources() {
        let switchToResources = GlobalStatusPanelController.resolveOpenPanelCapsuleClick(
            pointX: 140,
            capsuleMinX: 100,
            keepAwakeMaxX: 126,
            quotaMaxX: nil,
            resourcesMinX: 127,
            activeTab: .quota
        )
        #expect(switchToResources == .selectTab(.resources))

        let dismissResources = GlobalStatusPanelController.resolveOpenPanelCapsuleClick(
            pointX: 140,
            capsuleMinX: 100,
            keepAwakeMaxX: 126,
            quotaMaxX: nil,
            resourcesMinX: 127,
            activeTab: .resources
        )
        #expect(dismissResources == .dismiss)
    }
}
