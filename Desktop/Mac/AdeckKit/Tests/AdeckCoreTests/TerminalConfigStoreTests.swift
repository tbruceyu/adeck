import Foundation
import XCTest
@testable import AdeckHUD

final class TerminalConfigStoreTests: XCTestCase {
    func testLoadsCommonVisualSettings() throws {
        let url = try temporaryConfig(
            """
            cursor-style = bar
            cursor-style-blink = false
            background-blur = macos-glass-regular
            background-opacity-cells = true
            minimum-contrast = 1.1
            unfocused-split-opacity = 0.8
            window-padding-balance = equal
            window-padding-color = extend
            macos-titlebar-style = tabs
            copy-on-select = none
            """
        )
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let values = try TerminalConfigStore(path: url.path).load().values
        XCTAssertEqual(values.cursorStyle, "bar")
        XCTAssertEqual(values.cursorStyleBlink, "false")
        XCTAssertEqual(values.backgroundBlur, "macos-glass-regular")
        XCTAssertEqual(values.backgroundOpacityCells, "true")
        XCTAssertEqual(values.minimumContrast, "1.1")
        XCTAssertEqual(values.unfocusedSplitOpacity, "0.8")
        XCTAssertEqual(values.windowPaddingBalance, "equal")
        XCTAssertEqual(values.windowPaddingColor, "extend")
        XCTAssertEqual(values.macosTitlebarStyle, "tabs")
        XCTAssertEqual(values.copyOnSelect, "none")
    }

    func testSavesNewSettingsWithoutDroppingUnmanagedLines() throws {
        let url = try temporaryConfig("custom-shader = keep-me\n")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = TerminalConfigStore(path: url.path)
        let loaded = try store.load()
        var values = loaded.values
        values.cursorStyle = "underline"
        values.windowColorSpace = "display-p3"
        values.mouseHideWhileTyping = "true"

        guard case .saved = try store.save(values: values, loadedContent: loaded.content) else {
            return XCTFail("Expected the settings write to succeed")
        }
        let content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(content.contains("custom-shader = keep-me"))
        XCTAssertTrue(content.contains("cursor-style = underline"))
        XCTAssertTrue(content.contains("window-colorspace = display-p3"))
        XCTAssertTrue(content.contains("mouse-hide-while-typing = true"))
    }

    func testSaveClearsLegacyWindowThemeOverrideSoWindowFollowsTheme() throws {
        let url = try temporaryConfig("custom-shader = keep-me\nwindow-theme = light\n")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = TerminalConfigStore(path: url.path)
        let loaded = try store.load()
        XCTAssertTrue(TerminalConfigStore.hasWindowThemeOverride(loaded.content))

        var values = loaded.values
        values.theme = "TokyoNight"

        guard case .saved = try store.save(values: values, loadedContent: loaded.content) else {
            return XCTFail("Expected the settings write to succeed")
        }
        let content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(content.contains("custom-shader = keep-me"))
        XCTAssertTrue(content.contains("theme = TokyoNight"))
        XCTAssertFalse(content.contains("window-theme"))
        XCTAssertFalse(TerminalConfigStore.hasWindowThemeOverride(content))
    }

    func testParsesAndFormatsGhosttyKeybindSyntax() {
        let tabPrev = GhosttyKeybindSyntax.parseTrigger("cmd+shift+left_bracket")
        XCTAssertEqual(tabPrev?.canonicalString, "super+shift+[")
        XCTAssertEqual(tabPrev?.displayString, "⇧⌘[")

        let splitLeft = GhosttyKeybindSyntax.parseTrigger("opt+command+left")
        XCTAssertEqual(splitLeft?.canonicalString, "super+alt+arrow_left")
        XCTAssertEqual(splitLeft?.displayString, "⌥⌘←")

        let quick = GhosttyKeybindSyntax.parseTrigger("global:opt+space")
        XCTAssertEqual(quick?.canonicalString, "global:alt+space")
        XCTAssertEqual(quick?.isGlobal, true)
        XCTAssertEqual(quick?.displayString, "⌥Space")
        XCTAssertEqual(
            GhosttyKeybindSyntax.toggleGlobal(in: "global:alt+space", enabled: false),
            "alt+space"
        )

        let splitEq = GhosttyKeybindSyntax.splitTriggerAndAction("super+==increase_font_size:1")
        XCTAssertEqual(splitEq?.trigger, "super+=")
        XCTAssertEqual(splitEq?.action, "increase_font_size:1")
        XCTAssertEqual(GhosttyKeybindSyntax.parseTrigger("super+=")?.canonicalString, "super+equal")

        XCTAssertTrue(GhosttyKeybindSyntax.isComplexTrigger("ctrl+a>n"))
        XCTAssertTrue(GhosttyKeybindSyntax.isComplexTrigger("chain"))
        XCTAssertTrue(GhosttyKeybindSyntax.isComplexTrigger("nav/ctrl+h"))
        XCTAssertFalse(GhosttyKeybindSyntax.isComplexTrigger("super+/"))
    }

    func testSavesSwappedDisabledAndResetKeybindsWhilePreservingUnmanagedRules() throws {
        let initial = """
        theme = Dracula
        keybind = ctrl+a>n=new_tab
        keybind = super+b=text:hello
        keybind = cmd+alt+left=previous_tab
        """
        let url = try temporaryConfig(initial)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = TerminalConfigStore(path: url.path)

        let loaded = try store.load()
        XCTAssertEqual(loaded.values.keybinds["previous_tab"], .custom("super+alt+arrow_left"))
        XCTAssertEqual(loaded.values.unmanagedKeybinds, ["ctrl+a>n=new_tab", "super+b=text:hello"])

        // Swap previous_tab and goto_split:previous, disable close_surface, and add global quick terminal.
        var values = loaded.values
        values.keybinds["previous_tab"] = .custom("super+[")
        values.keybinds["goto_split:previous"] = .custom("super+shift+[")
        values.keybinds["close_surface"] = .disabled
        values.keybinds["toggle_quick_terminal"] = .custom("global:alt+space")

        guard case .saved = try store.save(values: values, loadedContent: loaded.content) else {
            return XCTFail("Expected save to succeed")
        }

        let written = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(written.contains("theme = Dracula"))
        XCTAssertTrue(written.contains("keybind = ctrl+a>n=new_tab"))
        XCTAssertTrue(written.contains("keybind = super+b=text:hello"))
        XCTAssertTrue(written.contains("keybind = super+shift+[=unbind"))
        XCTAssertTrue(written.contains("keybind = super+[=unbind"))
        XCTAssertTrue(written.contains("keybind = super+w=unbind"))
        XCTAssertTrue(written.contains("keybind = super+[=previous_tab"))
        XCTAssertTrue(written.contains("keybind = super+shift+[=goto_split:previous"))
        XCTAssertTrue(written.contains("keybind = global:alt+space=toggle_quick_terminal"))

        // Unbind lines must appear BEFORE custom binding lines so swapping works.
        let unbindIdx = try XCTUnwrap(written.range(of: "keybind = super+[=unbind")?.lowerBound)
        let customIdx = try XCTUnwrap(written.range(of: "keybind = super+[=previous_tab")?.lowerBound)
        XCTAssertLessThan(unbindIdx, customIdx)

        // Round-trip reload must produce the exact same state.
        let reloaded = try store.load()
        XCTAssertEqual(reloaded.values.keybinds["previous_tab"], .custom("super+["))
        XCTAssertEqual(reloaded.values.keybinds["goto_split:previous"], .custom("super+shift+["))
        XCTAssertEqual(reloaded.values.keybinds["close_surface"], .disabled)
        XCTAssertEqual(reloaded.values.keybinds["toggle_quick_terminal"], .custom("global:alt+space"))
        XCTAssertEqual(reloaded.values.unmanagedKeybinds, ["ctrl+a>n=new_tab", "super+b=text:hello"])

        // Resetting all managed keybinds removes managed lines but keeps unmanaged rules.
        var resetValues = reloaded.values
        resetValues.keybinds.removeAll()
        guard case .saved = try store.save(values: resetValues, loadedContent: reloaded.content) else {
            return XCTFail("Expected reset save to succeed")
        }
        let afterReset = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(afterReset.contains("keybind = ctrl+a>n=new_tab"))
        XCTAssertTrue(afterReset.contains("keybind = super+b=text:hello"))
        XCTAssertFalse(afterReset.contains("previous_tab"))
        XCTAssertFalse(afterReset.contains("close_surface"))
        XCTAssertFalse(afterReset.contains("super+w=unbind"))
        XCTAssertFalse(afterReset.contains("toggle_quick_terminal"))
    }

    func testDetectsConflictsAndAllCatalogSpecsAreLocalized() {
        // Default has no conflicts among managed specs.
        XCTAssertTrue(GhosttyKeybindSyntax.conflicts(for: [:]).isEmpty)

        // Binding next_tab to previous_tab's default triggers a conflict.
        let conflicts = GhosttyKeybindSyntax.conflicts(for: [
            "next_tab": .custom("super+shift+[")
        ])
        XCTAssertEqual(conflicts["next_tab"]?.map(\.action), ["previous_tab"])
        XCTAssertEqual(conflicts["previous_tab"]?.map(\.action), ["next_tab"])

        // Disabling previous_tab resolves the conflict.
        let resolved = GhosttyKeybindSyntax.conflicts(for: [
            "previous_tab": .disabled,
            "next_tab": .custom("super+shift+[")
        ])
        XCTAssertTrue(resolved.isEmpty)

        let en = L10n.strings["en"] ?? [:]
        let zh = L10n.strings["zh"] ?? [:]
        for group in TerminalKeybindGroup.allCases {
            XCTAssertNotNil(en[group.titleKey], "Missing en key \(group.titleKey)")
            XCTAssertNotNil(zh[group.titleKey], "Missing zh key \(group.titleKey)")
        }
        for spec in TerminalKeybindCatalog.all {
            XCTAssertNotNil(en[spec.titleKey], "Missing en key \(spec.titleKey)")
            XCTAssertNotNil(zh[spec.titleKey], "Missing zh key \(spec.titleKey)")
        }
    }

    private func temporaryConfig(_ content: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("config")
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
