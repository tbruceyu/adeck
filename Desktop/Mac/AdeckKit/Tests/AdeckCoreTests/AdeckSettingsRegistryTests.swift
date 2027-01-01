import Foundation
import XCTest
@testable import AdeckHUD

@MainActor
final class AdeckSettingsRegistryTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!
    private var configPath: String!
    private var reloadCount = 0
    private var refreshUICount = 0
    private var launchAtLoginValue = false
    private var agentHooksValue = false
    private var handledApprovalsValue = false
    private var pluginSessionModeAppliedCount = 0
    private var experimentalAdeckDaemonValue = false
    private var experimentalVaultValue = false
    private var weChatEnabledValue = false
    private var runningLanguage = "en"
    private var remoteAccess: RemoteAccessIntegration!
    private var registry: AdeckSettingsRegistry!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "dev.adeck.tests.settings-registry.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)

        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-settings-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        configPath = tempDir.appendingPathComponent("config").path
        try "font-size = 14\n".write(toFile: configPath, atomically: true, encoding: .utf8)

        reloadCount = 0
        refreshUICount = 0
        launchAtLoginValue = false
        agentHooksValue = false
        handledApprovalsValue = false
        pluginSessionModeAppliedCount = 0
        experimentalAdeckDaemonValue = false
        experimentalVaultValue = false
        weChatEnabledValue = false
        runningLanguage = "en"

        remoteAccess = RemoteAccessIntegration()
        remoteAccess.setEnabled = { [weak self] enabled in
            self?.remoteAccess.update(
                username: "tester",
                signedIn: true,
                connected: enabled,
                enabled: enabled,
                errorMessage: nil
            )
        }
        remoteAccess.setServerURL = { [weak self] url in
            self?.remoteAccess.updateServerURL(url)
        }
        remoteAccess.setStandaloneMode = { [weak self] standalone in
            self?.remoteAccess.updateStandaloneMode(standalone)
        }
        remoteAccess.setDeviceLabel = { [weak self] label in
            self?.remoteAccess.update(
                username: "tester",
                signedIn: true,
                connected: false,
                enabled: false,
                errorMessage: nil,
                deviceLabel: label,
                defaultDeviceName: "My Mac"
            )
            return true
        }

        registry = AdeckSettingsRegistry(
            defaults: defaults,
            terminalConfigPathProvider: { [weak self] in self?.configPath },
            reloadTerminalConfig: { [weak self] in self?.reloadCount += 1 },
            refreshSettingsUI: { [weak self] in self?.refreshUICount += 1 },
            readLaunchAtLogin: { [weak self] in self?.launchAtLoginValue ?? false },
            applyLaunchAtLogin: { [weak self] enabled in
                self?.launchAtLoginValue = enabled
                return .updated(enabled ? .enabled : .disabled)
            },
            readAgentHooks: { [weak self] in self?.agentHooksValue ?? false },
            applyAgentHooks: { [weak self] enabled in
                self?.agentHooksValue = enabled
                return true
            },
            applyHandleApprovals: { [weak self] enabled in
                self?.handledApprovalsValue = enabled
            },
            applyPluginSessionMode: { [weak self] in
                self?.pluginSessionModeAppliedCount += 1
            },
            readExperimentalAdeckDaemon: { [weak self] in self?.experimentalAdeckDaemonValue ?? false },
            writeExperimentalAdeckDaemon: { [weak self] in self?.experimentalAdeckDaemonValue = $0 },
            readExperimentalPersonalAIVault: { [weak self] in self?.experimentalVaultValue ?? false },
            writeExperimentalPersonalAIVault: { [weak self] in self?.experimentalVaultValue = $0 },
            remoteAccessProvider: { [weak self] in self?.remoteAccess ?? RemoteAccessIntegration() },
            readWeChatEnabled: { [weak self] in self?.weChatEnabledValue ?? false },
            writeWeChatEnabled: { [weak self] in self?.weChatEnabledValue = $0 },
            currentRunningLanguage: { [weak self] in self?.runningLanguage ?? "en" }
        )
    }

    override func tearDown() async throws {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try await super.tearDown()
    }

    // MARK: - Behavioral Tests

    func testListAndAliasResolutionWork() throws {
        let all = registry.list()
        let count = try XCTUnwrap(all["count"] as? Int)
        XCTAssertGreaterThan(count, 50)

        let generalOnly = registry.list(category: "general")
        let generalItems = try XCTUnwrap(generalOnly["settings"] as? [[String: Any]])
        XCTAssertTrue(generalItems.allSatisfy { ($0["category"] as? String) == "general" })

        let byAlias = try registry.get(key: "font-size")
        XCTAssertEqual(byAlias["key"] as? String, "terminal.font-size")
        XCTAssertEqual(byAlias["value"] as? Double, 14.0)
        XCTAssertEqual(byAlias["effect"] as? String, "instant")
        XCTAssertEqual(byAlias["restart_required"] as? Bool, false)
    }

    func testInstantSettingsApplyImmediatelyAndReload() async throws {
        // Terminal config instant change reloads Ghostty config and refreshes Settings UI.
        let fontRes = try await registry.set(key: "terminal.font-size", rawValue: "16")
        XCTAssertEqual(fontRes["value"] as? Double, 16.0)
        XCTAssertEqual(fontRes["changed"] as? Bool, true)
        XCTAssertEqual(fontRes["effect"] as? String, "instant")
        XCTAssertEqual(fontRes["restart_required"] as? Bool, false)
        XCTAssertNil(fontRes["notice"])
        XCTAssertEqual(reloadCount, 1)
        XCTAssertEqual(refreshUICount, 1)
        let savedConfig = try String(contentsOfFile: configPath, encoding: .utf8)
        XCTAssertTrue(savedConfig.contains("font-size = 16"))

        // Memory reclamation supports domain-friendly shorthands (`auto`, `off`, MB steps).
        let memRes = try await registry.set(key: "performance.memory-reclamation-mb", rawValue: "off")
        XCTAssertEqual(memRes["value"] as? Int, 0)
        XCTAssertEqual(memRes["restart_required"] as? Bool, false)
        let memAuto = try await registry.set(key: "performance.memory-reclamation-mb", rawValue: "auto")
        XCTAssertEqual(memAuto["value"] as? Int, -1)

        // Agent hooks & plugin session mode invoke live side effects identically to Settings UI.
        let hooksRes = try await registry.set(key: "agent.hooks.enabled", rawValue: "true")
        XCTAssertEqual(hooksRes["value"] as? Bool, true)
        XCTAssertTrue(agentHooksValue)

        _ = try await registry.set(key: "agent.plugin-session-mode", rawValue: "merge")
        XCTAssertEqual(pluginSessionModeAppliedCount, 1)

        // Dynamic File Preview format key.
        let pdfRes = try await registry.set(key: "file-preview.format.pdf", rawValue: "false")
        XCTAssertEqual(pdfRes["value"] as? Bool, false)
        XCTAssertFalse(FilePreviewSettings.isEnabled(format: "pdf", category: .document, defaults: defaults))

        // Dynamic Terminal keybind key.
        let kbRes = try await registry.set(key: "terminal.keybind.new_tab", rawValue: "super+shift+t")
        XCTAssertEqual(kbRes["value"] as? String, "super+shift+t")
        let kbReset = try await registry.reset(key: "terminal.keybind.new_tab")
        XCTAssertEqual(kbReset["value"] as? String, "super+t")

        // Arbitrary raw Ghostty config key.
        let scrollRes = try await registry.set(key: "terminal.scrollback-limit", rawValue: "50000")
        XCTAssertEqual(scrollRes["value"] as? String, "50000")
        let updatedConfig = try String(contentsOfFile: configPath, encoding: .utf8)
        XCTAssertTrue(updatedConfig.contains("scrollback-limit = 50000"))

        // Tab close return order applies instantaneously via canonical key & alias.
        let tabOrderRes = try await registry.set(key: "tab-close-return-order", rawValue: "natural")
        XCTAssertEqual(tabOrderRes["key"] as? String, "terminal.tab-close-return-order")
        XCTAssertEqual(tabOrderRes["value"] as? String, "natural")
        XCTAssertEqual(tabOrderRes["effect"] as? String, "instant")
        XCTAssertEqual(TabNavigationSettings.closeReturnOrder(defaults: defaults), .natural)
        let tabOrderReset = try await registry.reset(key: "terminal.tab-close-return-order")
        XCTAssertEqual(tabOrderReset["value"] as? String, "last_visited")
        XCTAssertEqual(TabNavigationSettings.closeReturnOrder(defaults: defaults), .lastVisited)

        // Sidebar tree guide line width applies instantaneously via canonical key & alias.
        let guideRes = try await registry.set(key: "sidebar-tree-guide-width", rawValue: "2.5")
        XCTAssertEqual(guideRes["key"] as? String, "terminal.sidebar-tree-guide-width")
        XCTAssertEqual(guideRes["value"] as? Double, 2.5)
        XCTAssertEqual(guideRes["effect"] as? String, "instant")
        XCTAssertEqual(SidebarAppearanceSettings.treeGuideWidth(defaults: defaults), 2.5)
        let guideHidden = try await registry.set(key: "terminal.sidebar-tree-guide-width", rawValue: "0")
        XCTAssertEqual(guideHidden["value"] as? Double, 0.0)
        XCTAssertEqual(SidebarAppearanceSettings.treeGuideWidth(defaults: defaults), 0.0)
        let guideReset = try await registry.reset(key: "terminal.sidebar-tree-guide-width")
        XCTAssertEqual(guideReset["value"] as? Double, SidebarAppearanceSettings.defaultTreeGuideWidth)
        XCTAssertEqual(
            SidebarAppearanceSettings.treeGuideWidth(defaults: defaults),
            SidebarAppearanceSettings.defaultTreeGuideWidth
        )
    }

    func testRestartRequiredSettingsEmitRestartReminder() async throws {
        // Language change differing from running language must require restart and emit notice.
        let langRes = try await registry.set(key: "general.language", rawValue: "zh-Hans")
        XCTAssertEqual(langRes["value"] as? String, "zh-Hans")
        XCTAssertEqual(langRes["effect"] as? String, "restart")
        XCTAssertEqual(langRes["restart_required"] as? Bool, true)
        let langNotice = try XCTUnwrap(langRes["notice"] as? String)
        XCTAssertTrue(langNotice.localizedCaseInsensitiveContains("restart"))

        // Switching back to the already-running language clears restart_required.
        let langBack = try await registry.set(key: "general.language", rawValue: "en")
        XCTAssertEqual(langBack["restart_required"] as? Bool, false)

        // Background opacity requires restart.
        let opacityRes = try await registry.set(key: "background-opacity", rawValue: "0.85")
        XCTAssertEqual(opacityRes["key"] as? String, "terminal.background-opacity")
        XCTAssertEqual(opacityRes["effect"] as? String, "restart")
        XCTAssertEqual(opacityRes["restart_required"] as? Bool, true)
        XCTAssertNotNil(opacityRes["notice"])

        // agent-api requires restart.
        let apiRes = try await registry.set(key: "terminal.agent-api", rawValue: "false")
        XCTAssertEqual(apiRes["effect"] as? String, "restart")
        XCTAssertEqual(apiRes["restart_required"] as? Bool, true)
        XCTAssertNotNil(apiRes["notice"])
    }

    func testNewWindowSettingsEmitNewWindowTimingAndNotice() async throws {
        let titlebarRes = try await registry.set(key: "terminal.macos-titlebar-style", rawValue: "hidden")
        XCTAssertEqual(titlebarRes["effect"] as? String, "new_window")
        XCTAssertEqual(titlebarRes["restart_required"] as? Bool, false)
        let notice = try XCTUnwrap(titlebarRes["notice"] as? String)
        XCTAssertTrue(notice.localizedCaseInsensitiveContains("newly opened windows"))
    }

    func testValidationRejectsInvalidValuesWithoutMutating() async {
        do {
            _ = try await registry.set(key: "terminal.font-size", rawValue: "999")
            XCTFail("Expected out-of-range font-size to fail")
        } catch let err as AdeckSettingsError {
            if case .invalidValue(let key, _) = err {
                XCTAssertEqual(key, "terminal.font-size")
            } else {
                XCTFail("Unexpected error: \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await registry.set(key: "agent.plugin-session-mode", rawValue: "bogus")
            XCTFail("Expected invalid enum value to fail")
        } catch {
            // Expected
        }

        do {
            _ = try await registry.set(key: "terminal.tab-close-return-order", rawValue: "random_order")
            XCTFail("Expected invalid tab close return order to fail")
        } catch {
            // Expected
        }

        do {
            _ = try await registry.set(key: "terminal.sidebar-tree-guide-width", rawValue: "9")
            XCTFail("Expected out-of-range sidebar tree guide width to fail")
        } catch {
            // Expected
        }

        do {
            _ = try await registry.set(key: "terminal.sidebar-tree-guide-width", rawValue: "-0.5")
            XCTFail("Expected negative sidebar tree guide width to fail")
        } catch {
            // Expected
        }

        do {
            _ = try registry.get(key: "does.not.exist")
            XCTFail("Expected unknown key error")
        } catch let err as AdeckSettingsError {
            XCTAssertEqual(err, .unknownKey("does.not.exist"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testExternalSettingsRegistrationSupportsHostAppProviders() async throws {
        var engine = "claude"
        registry.registerExternal([
            AdeckSettingDescriptor(
                key: "adeck_daemon.driver-engine",
                category: .adeckDaemon,
                valueType: .enumeration(["claude", "codex"]),
                effect: .instant,
                defaultValue: .string("claude"),
                backing: .userDefaults("adeckDaemon.settings.defaultWorkerProfile"),
                description: "Test AdeckDaemon driver engine.",
                getter: { .string(engine) },
                setter: { value in
                    if case .string(let next) = value { engine = next }
                    return AdeckSettingApplyOutcome()
                }
            ),
        ])

        let res = try await registry.set(key: "adeck_daemon.driver-engine", rawValue: "codex")
        XCTAssertEqual(res["value"] as? String, "codex")
        XCTAssertEqual(engine, "codex")
    }

    // MARK: - Hard-Constraint Architecture Gates

    /// HARD GATE 1: Every key managed in `TerminalConfigStore.managedKeys` MUST
    /// be registered in `AdeckSettingsRegistry` so CLI parity never drifts.
    func testEveryTerminalManagedKeyIsRegisteredForCLI() {
        let registered = registry.allRegisteredTerminalConfigKeys()
        let missing = TerminalConfigStore.managedKeys.filter { !registered.contains($0) }
        XCTAssertTrue(
            missing.isEmpty,
            """
            New TerminalConfigStore.managedKeys are missing from AdeckSettingsRegistry: \(missing).
            Add matching AdeckBuiltInSettingID cases and descriptors in AdeckSettingsRegistry.swift so `adeck +ctl config` supports them.
            """
        )
    }

    /// HARD GATE 2: Canonical keys and aliases in `AdeckSettingsRegistry` must
    /// never collide so CLI lookups are always deterministic.
    func testNoDuplicateKeysOrAliasesInRegistry() {
        var seen: [String: String] = [:]
        for descriptor in registry.allDescriptors() {
            let names = [descriptor.key] + descriptor.aliases
            for name in names {
                let normalized = name.lowercased()
                if let existing = seen[normalized] {
                    XCTFail("Duplicate setting key/alias '\(name)' claimed by both '\(existing)' and '\(descriptor.key)'")
                }
                seen[normalized] = descriptor.key
            }
        }
    }

    /// HARD GATE 3: Every `@AppStorage` / `SettingsKey` user-facing setting bound
    /// in `SettingsView.swift` MUST be registered in `AdeckSettingsRegistry` (or
    /// explicitly justified in `explicitlyNonCLISettingsKeys`).
    func testEverySettingsViewPreferenceKeyIsRegisteredForCLI() throws {
        let settingsViewURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AdeckCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AdeckKit
            .appendingPathComponent("Sources/AdeckHUD/SettingsView.swift")
        let source = try String(contentsOf: settingsViewURL, encoding: .utf8)

        let registeredKeys = registry.allRegisteredUserDefaultsKeys()

        // Only keys that represent opaque multi-object JSON lists or interactive
        // OS-level dialogs (not scalar CLI config values) may appear here.
        let explicitlyNonCLISettingsKeys: Set<String> = [
            "AgenticLauncher.customCommands",
            "AgenticLauncher.quicklinks",
        ]

        // 1. Check all literal `@AppStorage("...")` bindings.
        let literalAppStoragePattern = try NSRegularExpression(
            pattern: #"@AppStorage\(\s*"([^"]+)"\s*\)"#
        )
        let nsRange = NSRange(source.startIndex..<source.endIndex, in: source)
        var missingKeys: [String] = []
        for match in literalAppStoragePattern.matches(in: source, range: nsRange) {
            if let keyRange = Range(match.range(at: 1), in: source) {
                let key = String(source[keyRange])
                if !registeredKeys.contains(key) && !explicitlyNonCLISettingsKeys.contains(key) {
                    missingKeys.append(key)
                }
            }
        }

        // 2. Check all `@AppStorage(SettingsKey.<prop>)` bindings.
        let settingsKeyMap: [String: String] = [
            "appLanguage": SettingsKey.appLanguage,
            "launchAtLogin": SettingsKey.launchAtLogin,
            "handleApprovalsInAgentStatus": SettingsKey.handleApprovalsInAgentStatus,
            "autoExpandOnCompletion": SettingsKey.autoExpandOnCompletion,
            "statusBarShowTerminal": SettingsKey.statusBarShowTerminal,
            "statusBarShowBot": SettingsKey.statusBarShowBot,
            "statusBarNotifyTerminal": SettingsKey.statusBarNotifyTerminal,
            "statusBarNotifyBot": SettingsKey.statusBarNotifyBot,
            "smartSuppress": SettingsKey.smartSuppress,
            "pluginSessionMode": SettingsKey.pluginSessionMode,
            "sessionTimeout": SettingsKey.sessionTimeout,
            "rotationInterval": SettingsKey.rotationInterval,
            "maxToolHistory": SettingsKey.maxToolHistory,
            "autoApproveTools": SettingsKey.autoApproveTools,
            "excludedHookCwdSubstrings": SettingsKey.excludedHookCwdSubstrings,
            "webhookEnabled": SettingsKey.webhookEnabled,
            "webhookURL": SettingsKey.webhookURL,
            "webhookEventFilter": SettingsKey.webhookEventFilter,
            "agentHibernationEnabled": SettingsKey.agentHibernationEnabled,
            "agentHibernationIdleMinutes": SettingsKey.agentHibernationIdleMinutes,
            "weChatChannelEnabled": SettingsKey.weChatChannelEnabled,
        ]
        let settingsKeyRefPattern = try NSRegularExpression(
            pattern: #"SettingsKey\.([A-Za-z0-9_]+)"#
        )
        for match in settingsKeyRefPattern.matches(in: source, range: nsRange) {
            if let propRange = Range(match.range(at: 1), in: source) {
                let prop = String(source[propRange])
                guard let resolvedKey = settingsKeyMap[prop] else {
                    missingKeys.append("SettingsKey.\(prop)")
                    continue
                }
                if !registeredKeys.contains(resolvedKey) && !explicitlyNonCLISettingsKeys.contains(resolvedKey) {
                    missingKeys.append("SettingsKey.\(prop) (\(resolvedKey))")
                }
            }
        }

        XCTAssertTrue(
            missingKeys.isEmpty,
            """
            SettingsView.swift binds preference key(s) not registered in AdeckSettingsRegistry: \(missingKeys).
            Register every new setting in AdeckSettingsRegistry.swift (AdeckBuiltInSettingID) so `adeck +ctl config` stays in sync with Settings UI.
            """
        )
    }

    /// HARD GATE 4: Every `static let *Key = "..."` persistent preference declared
    /// in `AdeckDaemonSettings.swift` MUST be registered inside `registerInSettingsRegistry`.
    func testEveryAdeckDaemonSettingsKeyIsRegisteredInSwiftSource() throws {
        let adeckDaemonSettingsURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AdeckCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AdeckKit
            .deletingLastPathComponent() // macos
            .appendingPathComponent("Sources/Features/AdeckDaemon/AdeckDaemonSettings.swift")
        let source = try String(contentsOf: adeckDaemonSettingsURL, encoding: .utf8)

        guard let regStart = source.range(of: "func registerInSettingsRegistry") else {
            XCTFail("AdeckDaemonSettings.swift must implement registerInSettingsRegistry(_:)")
            return
        }
        let registrationBody = String(source[regStart.lowerBound...])

        let keyDeclPattern = try NSRegularExpression(
            pattern: #"static let ([A-Za-z0-9_]+Key)\s*=\s*"([^"]+)""#
        )
        let nsRange = NSRange(source.startIndex..<source.endIndex, in: source)
        var missing: [String] = []
        for match in keyDeclPattern.matches(in: source, range: nsRange) {
            if let propRange = Range(match.range(at: 1), in: source) {
                let prop = String(source[propRange])
                if !registrationBody.contains("Self.\(prop)") && !registrationBody.contains(prop) {
                    missing.append(prop)
                }
            }
        }

        XCTAssertTrue(
            missing.isEmpty,
            """
            AdeckDaemonSettings.swift declares persistent key(s) not registered in registerInSettingsRegistry: \(missing).
            Add a matching AdeckSettingDescriptor in AdeckDaemonSettings.registerInSettingsRegistry(_:) so `adeck +ctl config` supports it.
            """
        )
    }

    func testOnboardingBubblesSettingRoundTripAndAlias() async throws {
        let initial = try registry.get(key: "onboarding.bubbles-enabled")
        XCTAssertEqual(initial["key"] as? String, "onboarding.bubbles-enabled")
        XCTAssertEqual(initial["value"] as? Bool, true)
        XCTAssertEqual(initial["effect"] as? String, "instant")

        let disabled = try await registry.set(key: "floating-bubbles", rawValue: "false")
        XCTAssertEqual(disabled["key"] as? String, "onboarding.bubbles-enabled")
        XCTAssertEqual(disabled["value"] as? Bool, false)
        XCTAssertFalse(FloatingBubbleSettings.isEnabled(defaults: defaults))

        let reset = try await registry.reset(key: "onboarding.bubbles-enabled")
        XCTAssertEqual(reset["value"] as? Bool, true)
        XCTAssertTrue(FloatingBubbleSettings.isEnabled(defaults: defaults))
    }
}
