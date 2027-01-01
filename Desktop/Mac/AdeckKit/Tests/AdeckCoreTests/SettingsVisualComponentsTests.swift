import XCTest
@testable import AdeckHUD

final class SettingsVisualComponentsTests: XCTestCase {
    func testParseGhosttyThemePalette() {
        let sample = """
        # Comment line
        background = #1e1e2e
        foreground = #cdd6f4
        cursor-color = #f5e0dc
        palette = 1=#f38ba8
        palette = 2=#a6e3a1
        palette = 3=#f9e2af
        palette = 4=#89b4fa
        palette = 5=#f5c2e7
        palette = 6=#94e2d5
        """

        let palette = TerminalThemePalette.parse(contents: sample)
        XCTAssertEqual(palette.backgroundHex, "#1e1e2e")
        XCTAssertEqual(palette.foregroundHex, "#cdd6f4")
        XCTAssertEqual(palette.cursorHex, "#f5e0dc")
        XCTAssertEqual(palette.accentRedHex, "#f38ba8")
        XCTAssertEqual(palette.accentGreenHex, "#a6e3a1")
        XCTAssertEqual(palette.accentYellowHex, "#f9e2af")
        XCTAssertEqual(palette.accentBlueHex, "#89b4fa")
        XCTAssertEqual(palette.accentPurpleHex, "#f5c2e7")
        XCTAssertEqual(palette.accentCyanHex, "#94e2d5")
    }

    func testParseThemeFallsBackCursorToForegroundAndHandlesBareHex() {
        let sample = """
        background = 112233
        foreground = aabbcc
        """
        let palette = TerminalThemePalette.parse(contents: sample)
        XCTAssertEqual(palette.backgroundHex, "#112233")
        XCTAssertEqual(palette.foregroundHex, "#aabbcc")
        XCTAssertEqual(palette.cursorHex, "#aabbcc")
    }

    func testResolveConditionalThemeExpression() {
        let expr = "light:Catppuccin Latte,dark:Catppuccin Mocha"
        XCTAssertEqual(
            TerminalThemePalette.resolveThemeName(from: expr, preferDark: false),
            "Catppuccin Latte"
        )
        XCTAssertEqual(
            TerminalThemePalette.resolveThemeName(from: expr, preferDark: true),
            "Catppuccin Mocha"
        )
        XCTAssertEqual(
            TerminalThemePalette.resolveThemeName(from: "Dracula", preferDark: true),
            "Dracula"
        )
        XCTAssertEqual(
            TerminalThemePalette.resolveThemeName(from: "   ", preferDark: false),
            ""
        )
    }

    func testSettingsSearchFindsEnglishAndChineseQueries() {
        let l10n = L10n.shared
        XCTAssertTrue(SettingsSearchCatalog.search("", l10n: l10n).isEmpty)

        let opacityMatches = SettingsSearchCatalog.search("透明度", l10n: l10n)
        XCTAssertTrue(opacityMatches.contains(where: { $0.page == .terminalAppearance }))

        let optionMatches = SettingsSearchCatalog.search("option alt", l10n: l10n)
        XCTAssertTrue(optionMatches.contains(where: { $0.page == .terminalInputSafety }))

        let hotkeyMatches = SettingsSearchCatalog.search("快捷键", l10n: l10n)
        XCTAssertTrue(hotkeyMatches.contains(where: { $0.page == .quickPalette && $0.qpTab == .overview }))

        let hibernationMatches = SettingsSearchCatalog.search("休眠", l10n: l10n)
        XCTAssertTrue(hibernationMatches.contains(where: { $0.page == .performance }))

        let accountZhMatches = SettingsSearchCatalog.search("账号", l10n: l10n)
        XCTAssertTrue(accountZhMatches.contains(where: { $0.page == .account }))

        let googleMatches = SettingsSearchCatalog.search("google", l10n: l10n)
        XCTAssertTrue(googleMatches.contains(where: { $0.page == .account }))

        let githubMatches = SettingsSearchCatalog.search("github", l10n: l10n)
        XCTAssertTrue(githubMatches.contains(where: { $0.page == .account }))

        let sessionMatches = SettingsSearchCatalog.search("会话", l10n: l10n)
        XCTAssertTrue(sessionMatches.contains(where: { $0.page == .account }))
    }

    func testAllSearchEntriesAndPagesHaveLocalizedStrings() {
        let en = L10n.strings["en"] ?? [:]
        let zh = L10n.strings["zh"] ?? [:]

        for page in SettingsPage.allCases {
            XCTAssertNotNil(en[page.rawValue], "Missing en title for SettingsPage.\(page.rawValue)")
            XCTAssertNotNil(zh[page.rawValue], "Missing zh title for SettingsPage.\(page.rawValue)")
        }

        for entry in SettingsSearchCatalog.allEntries {
            XCTAssertNotNil(en[entry.titleKey], "Missing en titleKey \(entry.titleKey)")
            XCTAssertNotNil(zh[entry.titleKey], "Missing zh titleKey \(entry.titleKey)")
            XCTAssertNotNil(en[entry.subtitleKey], "Missing en subtitleKey \(entry.subtitleKey)")
            XCTAssertNotNil(zh[entry.subtitleKey], "Missing zh subtitleKey \(entry.subtitleKey)")
        }
    }

    func testPaletteLightDarkDetectionAndConditionalExpression() {
        XCTAssertFalse(TerminalThemePalette.defaultDark.isLight)
        XCTAssertTrue(TerminalThemePalette.defaultLight.isLight)
        XCTAssertTrue(TerminalThemePalette.isConditionalExpression("light:Catppuccin Latte,dark:Catppuccin Mocha"))
        XCTAssertFalse(TerminalThemePalette.isConditionalExpression("TokyoNight"))
        XCTAssertFalse(TerminalThemePalette.isConditionalExpression(""))
    }

    @MainActor
    func testCuratedPresetsFilterAndSystemAdaptivePair() {
        let available = [
            "Catppuccin Latte",
            "Catppuccin Mocha",
            "Dracula",
            "GitHub Light Default",
            "Nord",
            "TokyoNight",
            "TokyoNight Day",
        ]
        let allPresets = TerminalThemeCatalog.shared.curatedPresets(
            for: .all,
            availableThemes: available,
            defaultTitle: "Default Colors",
            systemTitle: "System"
        )
        XCTAssertEqual(allPresets.first?.value, "")
        XCTAssertTrue(allPresets.contains(where: { $0.isAdaptive && $0.value == "light:Catppuccin Latte,dark:Catppuccin Mocha" }))
        XCTAssertTrue(allPresets.contains(where: { $0.value == "TokyoNight" }))
        XCTAssertTrue(allPresets.contains(where: { $0.value == "Catppuccin Latte" }))

        let darkPresets = TerminalThemeCatalog.shared.curatedPresets(
            for: .dark,
            availableThemes: available,
            defaultTitle: "Default Colors",
            systemTitle: "System"
        )
        XCTAssertEqual(darkPresets.first?.value, "")
        XCTAssertTrue(darkPresets.contains(where: { $0.value == "Nord" }))
        XCTAssertFalse(darkPresets.contains(where: { $0.value == "Catppuccin Latte" }))

        let lightPresets = TerminalThemeCatalog.shared.curatedPresets(
            for: .light,
            availableThemes: available,
            defaultTitle: "Default Colors",
            systemTitle: "System"
        )
        XCTAssertTrue(lightPresets.contains(where: { $0.value == "Catppuccin Latte" }))
        XCTAssertTrue(lightPresets.contains(where: { $0.value == "GitHub Light Default" }))
        XCTAssertFalse(lightPresets.contains(where: { $0.value == "TokyoNight" }))
    }

    @MainActor
    func testTerminalSettingsViewModelAutoSavesAndTriggersReload() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-settings-autosave-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let configURL = dir.appendingPathComponent("config.adeck")
        try "font-size = 13\nwindow-theme = light\n".write(to: configURL, atomically: true, encoding: .utf8)

        var reloadCount = 0
        let integration = TerminalSettingsIntegration()
        integration.configPathProvider = { configURL.path }
        integration.reloadConfig = { reloadCount += 1 }

        let model = TerminalSettingsViewModel(integration: integration)
        XCTAssertEqual(model.values.fontSize, "13")
        XCTAssertEqual(reloadCount, 0)

        // Re-selecting default theme clears any legacy `window-theme` override immediately.
        model.selectTheme("")
        let cleanedText = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertFalse(cleanedText.contains("window-theme"), "Expected legacy window-theme to be removed: \(cleanedText)")
        XCTAssertEqual(reloadCount, 1)

        model.selectTheme("Catppuccin Latte")
        model.values.macosTitlebarStyle = "hidden"

        try await Task.sleep(nanoseconds: 300_000_000)

        let savedText = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertTrue(savedText.contains("theme = Catppuccin Latte"), "Expected theme in saved config: \(savedText)")
        XCTAssertTrue(savedText.contains("macos-titlebar-style = hidden"), "Expected macos-titlebar-style in saved config: \(savedText)")
        XCTAssertFalse(savedText.contains("window-theme"), "Expected window-theme to remain omitted: \(savedText)")
        XCTAssertEqual(reloadCount, 2)
        XCTAssertFalse(model.hasUnsavedChanges)
    }

    func testRemoteAccessE2EEPopoverStringsAreLocalizedInPlainLanguage() {
        let en = L10n.strings["en"] ?? [:]
        let zh = L10n.strings["zh"] ?? [:]
        let keys = [
            "remote_access_e2ee_badge",
            "remote_access_e2ee_tooltip",
            "remote_access_e2ee_popover_title",
            "remote_access_e2ee_popover_body",
            "remote_access_e2ee_point_server",
            "remote_access_e2ee_point_route",
            "remote_access_e2ee_fingerprint_title",
            "remote_access_e2ee_fingerprint_hint",
            "remote_access_e2ee_copy_fingerprint",
            "remote_access_e2ee_copied",
            "remote_access_e2ee_learn_more",
        ]
        for key in keys {
            XCTAssertFalse((en[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Missing en key \(key)")
            XCTAssertFalse((zh[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Missing zh key \(key)")
        }
        // Keep the user-facing explanation free of intimidating low-level crypto protocol jargon.
        XCTAssertFalse((en["remote_access_e2ee_popover_body"] ?? "").contains("X25519"))
        XCTAssertFalse((zh["remote_access_e2ee_popover_body"] ?? "").contains("X25519"))
        XCTAssertFalse((en["remote_access_e2ee_tooltip"] ?? "").contains("DTLS"))
        XCTAssertFalse((zh["remote_access_e2ee_tooltip"] ?? "").contains("DTLS"))
    }
}
