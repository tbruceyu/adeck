import XCTest
@testable import AdeckHUD

@MainActor
final class ExperimentalFeaturesSettingsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "ExperimentalFeaturesSettingsTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testBothExperimentalFlagsDefaultToDisabled() {
        XCTAssertFalse(ExperimentalFeaturesSettings.isAdeckDaemonEnabled(defaults: defaults))
        XCTAssertFalse(ExperimentalFeaturesSettings.isPersonalAIVaultEnabled(defaults: defaults))
        XCTAssertFalse(ExperimentalFeaturesSettings.isSplitPaneVisualAgentEnabled(defaults: defaults))
        XCTAssertFalse(ExperimentalFeaturesSettings.isAgentSideChatEnabled(defaults: defaults))

        let settings = ExperimentalFeaturesSettings(defaults: defaults)
        XCTAssertFalse(settings.adeckDaemonEnabled)
        XCTAssertFalse(settings.personalAIVaultEnabled)
        XCTAssertFalse(settings.splitPaneVisualAgentEnabled)
        XCTAssertFalse(settings.agentSideChatEnabled)
    }

    func testTogglingFlagsPersistsAndPostsNotification() {
        let settings = ExperimentalFeaturesSettings(defaults: defaults)
        var notifications = 0
        let observer = NotificationCenter.default.addObserver(
            forName: ExperimentalFeaturesSettings.didChangeNotification,
            object: settings,
            queue: nil
        ) { _ in
            notifications += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        settings.adeckDaemonEnabled = true
        XCTAssertTrue(ExperimentalFeaturesSettings.isAdeckDaemonEnabled(defaults: defaults))
        XCTAssertFalse(ExperimentalFeaturesSettings.isPersonalAIVaultEnabled(defaults: defaults))

        settings.personalAIVaultEnabled = true
        XCTAssertTrue(ExperimentalFeaturesSettings.isPersonalAIVaultEnabled(defaults: defaults))
        XCTAssertEqual(notifications, 2)

        let reloaded = ExperimentalFeaturesSettings(defaults: defaults)
        XCTAssertTrue(reloaded.adeckDaemonEnabled)
        XCTAssertTrue(reloaded.personalAIVaultEnabled)
    }

    func testAdeckCloudSettingsRegistryAliasAndLocalization() async throws {
        var enabled = false
        let registry = AdeckSettingsRegistry(
            defaults: defaults,
            terminalConfigPathProvider: { nil },
            reloadTerminalConfig: {},
            readExperimentalPersonalAIVault: { enabled },
            writeExperimentalPersonalAIVault: { enabled = $0 }
        )
        let entry = try registry.get(key: "experimental.adeck-cloud")
        XCTAssertEqual(entry["key"] as? String, "experimental.personal-ai-vault")
        XCTAssertEqual(entry["value"] as? Bool, false)

        let updated = try await registry.set(key: "experimental.adeck-cloud", rawValue: "true")
        XCTAssertTrue(enabled)
        XCTAssertEqual(updated["value"] as? Bool, true)
        XCTAssertEqual(try registry.get(key: "experimental.personal-ai-vault")["value"] as? Bool, true)
    }

    func testAgentSideChatSettingsRegistryAliasAndDefaultDisabled() async throws {
        var enabled = false
        let registry = AdeckSettingsRegistry(
            defaults: defaults,
            terminalConfigPathProvider: { nil },
            reloadTerminalConfig: {},
            readExperimentalAgentSideChat: { enabled },
            writeExperimentalAgentSideChat: { enabled = $0 }
        )
        let entry = try registry.get(key: "experimental.btw")
        XCTAssertEqual(entry["key"] as? String, "experimental.agent-side-chat")
        XCTAssertEqual(entry["value"] as? Bool, false)

        let updated = try await registry.set(key: "experimental.btw", rawValue: "true")
        XCTAssertTrue(enabled)
        XCTAssertEqual(updated["value"] as? Bool, true)
        XCTAssertEqual(try registry.get(key: "experimental.agent-side-chat")["value"] as? Bool, true)
    }
}
