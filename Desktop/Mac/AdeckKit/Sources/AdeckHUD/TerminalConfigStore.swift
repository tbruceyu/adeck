import Foundation

@MainActor
final class TerminalSettingsIntegration {
    var configPathProvider: (() -> String?)?
    var reloadConfig: (() -> Void)?

    func configuredStore() -> TerminalConfigStore? {
        guard let path = configPathProvider?(), !path.isEmpty else { return nil }
        return TerminalConfigStore(path: path)
    }
}

struct TerminalSettingsValues: Equatable {
    var fontFamily = ""
    var fontSize = ""
    var theme = ""
    var windowColorSpace = ""
    var backgroundOpacity = ""
    var backgroundOpacityCells = ""
    var backgroundBlur = ""
    var minimumContrast = ""
    var cursorStyle = ""
    var cursorStyleBlink = ""
    var unfocusedSplitOpacity = ""
    var fontThicken = ""
    var fontThickenStrength = ""

    var windowPaddingX = ""
    var windowPaddingY = ""
    var windowPaddingBalance = ""
    var windowPaddingColor = ""
    var macosTitlebarStyle = ""
    var mouseHideWhileTyping = ""
    var quickTerminalPosition = ""
    var quickTerminalScreen = ""
    var quickTerminalAutohide = ""

    var macosOptionAsAlt = ""

    var copyOnSelect = ""
    var clipboardPasteProtection = ""
    var confirmCloseSurface = ""
    var isolatedSessionPreview = ""
    var autosuggestion = ""
    var sessionRestore = ""

    var agentApi = ""

    /// Managed Ghostty keybinding overrides keyed by canonical action string
    /// (e.g. `"previous_tab"` -> `.custom("super+alt+arrow_left")`).
    var keybinds: [String: TerminalKeybindOverride] = [:]
    /// Read-only list of non-managed `keybind = ...` values present in the
    /// config file (sequences, custom text bindings, etc.), preserved verbatim.
    var unmanagedKeybinds: [String] = []
}

enum TerminalConfigSaveResult {
    case saved
    case conflict(latestContent: String)
}

struct TerminalConfigStore {
    let path: String

    static let managedKeys: [String] = [
        "font-family",
        "font-size",
        "theme",
        "window-colorspace",
        "background-opacity",
        "background-opacity-cells",
        "background-blur",
        "minimum-contrast",
        "cursor-style",
        "cursor-style-blink",
        "unfocused-split-opacity",
        "font-thicken",
        "font-thicken-strength",
        "window-padding-x",
        "window-padding-y",
        "window-padding-balance",
        "window-padding-color",
        "macos-titlebar-style",
        "mouse-hide-while-typing",
        "quick-terminal-position",
        "quick-terminal-screen",
        "quick-terminal-autohide",
        "macos-option-as-alt",
        "copy-on-select",
        "clipboard-paste-protection",
        "confirm-close-surface",
        "isolated-session-preview",
        "autosuggestion",
        "session-restore",
        "agent-api",
    ]

    func load() throws -> (content: String, values: TerminalSettingsValues) {
        let content = try readContent()
        return (content, values(from: content))
    }

    func readValue(forKey key: String) throws -> String? {
        let content = try readContent()
        if key == "font-family" {
            return Self.getFirstConfigValue(content, key: key).map(Self.unquote)
        }
        return Self.getConfigValue(content, key: key)
    }

    func writeValue(_ value: String, forKey key: String) throws {
        var output = try readContent()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if key == "font-family" {
            output = Self.setFirstConfigValue(output, key: key, value: Self.quoteIfNeeded(trimmed))
        } else {
            output = Self.setConfigValue(output, key: key, value: trimmed)
        }
        if key == "theme" {
            output = Self.setConfigValue(output, key: "window-theme", value: "")
        }
        try writeContent(output)
    }

    func readManagedKeybind(action: String) throws -> TerminalKeybindOverride? {
        let content = try readContent()
        return Self.parseKeybinds(from: content).managed[action]
    }

    func writeManagedKeybind(action: String, override: TerminalKeybindOverride?) throws {
        let content = try readContent()
        var managed = Self.parseKeybinds(from: content).managed
        if let override {
            managed[action] = override
        } else {
            managed.removeValue(forKey: action)
        }
        let updated = Self.applyManagedKeybinds(managed, to: content)
        try writeContent(updated)
    }

    func save(values: TerminalSettingsValues, loadedContent: String, allowOverwrite: Bool = false) throws -> TerminalConfigSaveResult {
        let current = try readContent()
        if !allowOverwrite && TerminalConfigStore.hash(current) != TerminalConfigStore.hash(loadedContent) {
            return .conflict(latestContent: current)
        }

        var output = current
        for (key, value) in values.keyValuePairs {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if key == "font-family" {
                // Only the primary (first) font-family is managed here so any
                // configured fallback families are left untouched. Quote names
                // that contain spaces so multi-word families stay valid.
                output = Self.setFirstConfigValue(output, key: key, value: Self.quoteIfNeeded(trimmed))
            } else {
                output = Self.setConfigValue(output, key: key, value: trimmed)
            }
        }
        // Window appearance always follows the active theme (Ghostty's `auto`
        // for single themes and `system` for `light:...,dark:...` expressions),
        // so drop any legacy `window-theme` override previously written by Settings.
        output = Self.setConfigValue(output, key: "window-theme", value: "")
        output = Self.applyManagedKeybinds(values.keybinds, to: output)
        try writeContent(output)
        return .saved
    }

    static func hasWindowThemeOverride(_ content: String) -> Bool {
        guard let value = getConfigValue(content, key: "window-theme") else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func values(from content: String) -> TerminalSettingsValues {
        var values = TerminalSettingsValues()
        // `font-family` is a repeatable key: the first entry is the primary
        // (Latin) font and later entries are fallbacks (e.g. a CJK font). We
        // surface only the primary one here so editing it doesn't clobber the
        // configured fallback families. Surrounding quotes are stripped so the
        // value matches the font-picker options (which are unquoted names).
        values.fontFamily = Self.unquote(Self.getFirstConfigValue(content, key: "font-family") ?? "")
        values.fontSize = Self.getConfigValue(content, key: "font-size") ?? ""
        values.theme = Self.getConfigValue(content, key: "theme") ?? ""
        values.windowColorSpace = Self.getConfigValue(content, key: "window-colorspace") ?? ""
        values.backgroundOpacity = Self.getConfigValue(content, key: "background-opacity") ?? ""
        values.backgroundOpacityCells = Self.getConfigValue(content, key: "background-opacity-cells") ?? ""
        values.backgroundBlur = Self.getConfigValue(content, key: "background-blur") ?? ""
        values.minimumContrast = Self.getConfigValue(content, key: "minimum-contrast") ?? ""
        values.cursorStyle = Self.getConfigValue(content, key: "cursor-style") ?? ""
        values.cursorStyleBlink = Self.getConfigValue(content, key: "cursor-style-blink") ?? ""
        values.unfocusedSplitOpacity = Self.getConfigValue(content, key: "unfocused-split-opacity") ?? ""
        values.fontThicken = Self.getConfigValue(content, key: "font-thicken") ?? ""
        values.fontThickenStrength = Self.getConfigValue(content, key: "font-thicken-strength") ?? ""

        values.windowPaddingX = Self.getConfigValue(content, key: "window-padding-x") ?? ""
        values.windowPaddingY = Self.getConfigValue(content, key: "window-padding-y") ?? ""
        values.windowPaddingBalance = Self.getConfigValue(content, key: "window-padding-balance") ?? ""
        values.windowPaddingColor = Self.getConfigValue(content, key: "window-padding-color") ?? ""
        values.macosTitlebarStyle = Self.getConfigValue(content, key: "macos-titlebar-style") ?? ""
        values.mouseHideWhileTyping = Self.getConfigValue(content, key: "mouse-hide-while-typing") ?? ""
        values.quickTerminalPosition = Self.getConfigValue(content, key: "quick-terminal-position") ?? ""
        values.quickTerminalScreen = Self.getConfigValue(content, key: "quick-terminal-screen") ?? ""
        values.quickTerminalAutohide = Self.getConfigValue(content, key: "quick-terminal-autohide") ?? ""

        values.macosOptionAsAlt = Self.getConfigValue(content, key: "macos-option-as-alt") ?? ""

        values.copyOnSelect = Self.getConfigValue(content, key: "copy-on-select") ?? ""
        values.clipboardPasteProtection = Self.getConfigValue(content, key: "clipboard-paste-protection") ?? ""
        values.confirmCloseSurface = Self.getConfigValue(content, key: "confirm-close-surface") ?? ""
        values.isolatedSessionPreview = Self.getConfigValue(content, key: "isolated-session-preview") ?? ""
        values.autosuggestion = Self.getConfigValue(content, key: "autosuggestion") ?? ""
        values.sessionRestore = Self.getConfigValue(content, key: "session-restore") ?? ""

        values.agentApi = Self.getConfigValue(content, key: "agent-api") ?? ""

        let parsedKeybinds = Self.parseKeybinds(from: content)
        values.keybinds = parsedKeybinds.managed
        values.unmanagedKeybinds = parsedKeybinds.unmanaged
        return values
    }

    private func readContent() throws -> String {
        let url = URL(fileURLWithPath: path)
        if !FileManager.default.fileExists(atPath: path) {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try "".write(to: url, atomically: true, encoding: .utf8)
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func writeContent(_ content: String) throws {
        try content.write(to: URL(fileURLWithPath: path), atomically: true, encoding: .utf8)
    }

    private static func splitKV(_ line: String) -> (key: String, value: String)? {
        let trimmedStart = line.drop { $0 == " " || $0 == "\t" }
        guard !trimmedStart.isEmpty, !trimmedStart.hasPrefix("#"), let eq = line.firstIndex(of: "=") else {
            return nil
        }
        let key = line[..<eq].trimmingCharacters(in: .whitespaces)
        let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        return (key, value)
    }

    private static func getConfigValue(_ text: String, key: String) -> String? {
        var found: String?
        for line in text.components(separatedBy: "\n") {
            guard let kv = splitKV(line), kv.key == key else { continue }
            found = kv.value
        }
        return found
    }

    /// Like `getConfigValue`, but returns the value of the *first* occurrence
    /// of `key`. Used for repeatable keys such as `font-family` where the first
    /// entry is the primary value and later entries are fallbacks.
    private static func getFirstConfigValue(_ text: String, key: String) -> String? {
        for line in text.components(separatedBy: "\n") {
            guard let kv = splitKV(line), kv.key == key else { continue }
            return kv.value
        }
        return nil
    }

    private static func setConfigValue(_ text: String, key: String, value: String) -> String {
        var lines = text.components(separatedBy: "\n")
        if value.isEmpty {
            lines.removeAll { line in
                guard let kv = splitKV(line) else { return false }
                return kv.key == key
            }
            return lines.joined(separator: "\n")
        }

        var lastIndex: Int?
        for idx in lines.indices {
            guard let kv = splitKV(lines[idx]), kv.key == key else { continue }
            lastIndex = idx
        }

        if let lastIndex {
            lines[lastIndex] = "\(key) = \(value)"
            return lines.joined(separator: "\n")
        }

        var output = text
        if !output.isEmpty && !output.hasSuffix("\n") {
            output += "\n"
        }
        output += "\(key) = \(value)\n"
        return output
    }

    /// Like `setConfigValue`, but operates on the *first* occurrence of `key`
    /// so that repeatable keys (e.g. `font-family`) keep their remaining
    /// fallback entries intact. Clearing the value removes only the first
    /// occurrence.
    private static func setFirstConfigValue(_ text: String, key: String, value: String) -> String {
        var lines = text.components(separatedBy: "\n")

        var firstIndex: Int?
        for idx in lines.indices {
            guard let kv = splitKV(lines[idx]), kv.key == key else { continue }
            firstIndex = idx
            break
        }

        if value.isEmpty {
            if let firstIndex {
                lines.remove(at: firstIndex)
                return lines.joined(separator: "\n")
            }
            return text
        }

        if let firstIndex {
            lines[firstIndex] = "\(key) = \(value)"
            return lines.joined(separator: "\n")
        }

        var output = text
        if !output.isEmpty && !output.hasSuffix("\n") {
            output += "\n"
        }
        output += "\(key) = \(value)\n"
        return output
    }

    /// Strip a single pair of surrounding double quotes, if present.
    private static func unquote(_ value: String) -> String {
        guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else {
            return value
        }
        return String(value.dropFirst().dropLast())
    }

    /// Wrap a value in double quotes if it contains whitespace and isn't
    /// already quoted. Used for `font-family` names like "PingFang SC".
    private static func quoteIfNeeded(_ value: String) -> String {
        if value.isEmpty { return value }
        if value.hasPrefix("\"") && value.hasSuffix("\"") { return value }
        if value.contains(" ") { return "\"\(value)\"" }
        return value
    }

    private static func parseKeybinds(
        from content: String
    ) -> (managed: [String: TerminalKeybindOverride], unmanaged: [String]) {
        var managed: [String: TerminalKeybindOverride] = [:]
        var unmanaged: [String] = []

        for line in content.components(separatedBy: "\n") {
            guard let kv = splitKV(line), kv.key == "keybind" else { continue }
            let rawValue = kv.value
            guard let (rawTrigger, rawAction) = GhosttyKeybindSyntax.splitTriggerAndAction(rawValue),
                  !GhosttyKeybindSyntax.isComplexTrigger(rawTrigger) else {
                if !rawValue.isEmpty {
                    unmanaged.append(rawValue)
                }
                continue
            }

            if rawAction == "unbind" {
                if let signature = GhosttyKeybindSyntax.normalizedSignature(of: rawTrigger),
                   let spec = TerminalKeybindCatalog.specByNormalizedDefaultTrigger[signature] {
                    managed[spec.action] = .disabled
                } else {
                    unmanaged.append(rawValue)
                }
                continue
            }

            if let spec = TerminalKeybindCatalog.spec(forAction: rawAction) {
                let canonical = GhosttyKeybindSyntax.parseTrigger(rawTrigger)?.canonicalString ?? rawTrigger
                managed[spec.action] = .custom(canonical)
            } else {
                unmanaged.append(rawValue)
            }
        }

        return (managed, unmanaged)
    }

    private static func isManagedKeybindLine(_ line: String) -> Bool {
        guard let kv = splitKV(line), kv.key == "keybind" else { return false }
        guard let (rawTrigger, rawAction) = GhosttyKeybindSyntax.splitTriggerAndAction(kv.value),
              !GhosttyKeybindSyntax.isComplexTrigger(rawTrigger) else {
            return false
        }
        if rawAction == "unbind" {
            guard let signature = GhosttyKeybindSyntax.normalizedSignature(of: rawTrigger) else {
                return false
            }
            return TerminalKeybindCatalog.specByNormalizedDefaultTrigger[signature] != nil
        }
        return TerminalKeybindCatalog.spec(forAction: rawAction) != nil
    }

    private static func applyManagedKeybinds(
        _ keybinds: [String: TerminalKeybindOverride],
        to text: String
    ) -> String {
        var lines = text.components(separatedBy: "\n")
        lines.removeAll(where: isManagedKeybindLine)

        var unbindLines: [String] = []
        var seenUnbinds = Set<String>()
        var customLines: [String] = []

        for spec in TerminalKeybindCatalog.all {
            guard let override = keybinds[spec.action] else { continue }
            for defaultTrigger in spec.defaultTriggers {
                if seenUnbinds.insert(defaultTrigger).inserted {
                    unbindLines.append("keybind = \(defaultTrigger)=unbind")
                }
            }
            if case .custom(let rawTrigger) = override {
                let trimmed = rawTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    customLines.append("keybind = \(trimmed)=\(spec.action)")
                }
            }
        }

        let newLines = unbindLines + customLines
        guard !newLines.isEmpty else {
            return lines.joined(separator: "\n")
        }

        // Preserve trailing newline semantics cleanly when appending managed lines.
        let hadTrailingEmpty = lines.last == ""
        if hadTrailingEmpty {
            lines.removeLast()
        }
        lines.append(contentsOf: newLines)
        lines.append("")
        return lines.joined(separator: "\n")
    }

    private static func hash(_ text: String) -> Int {
        var hasher = Hasher()
        hasher.combine(text)
        return hasher.finalize()
    }
}

private extension TerminalSettingsValues {
    var keyValuePairs: [(String, String)] {
        [
            ("font-family", fontFamily),
            ("font-size", fontSize),
            ("theme", theme),
            ("window-colorspace", windowColorSpace),
            ("background-opacity", backgroundOpacity),
            ("background-opacity-cells", backgroundOpacityCells),
            ("background-blur", backgroundBlur),
            ("minimum-contrast", minimumContrast),
            ("cursor-style", cursorStyle),
            ("cursor-style-blink", cursorStyleBlink),
            ("unfocused-split-opacity", unfocusedSplitOpacity),
            ("font-thicken", fontThicken),
            ("font-thicken-strength", fontThickenStrength),
            ("window-padding-x", windowPaddingX),
            ("window-padding-y", windowPaddingY),
            ("window-padding-balance", windowPaddingBalance),
            ("window-padding-color", windowPaddingColor),
            ("macos-titlebar-style", macosTitlebarStyle),
            ("mouse-hide-while-typing", mouseHideWhileTyping),
            ("quick-terminal-position", quickTerminalPosition),
            ("quick-terminal-screen", quickTerminalScreen),
            ("quick-terminal-autohide", quickTerminalAutohide),
            ("macos-option-as-alt", macosOptionAsAlt),
            ("copy-on-select", copyOnSelect),
            ("clipboard-paste-protection", clipboardPasteProtection),
            ("confirm-close-surface", confirmCloseSurface),
            ("isolated-session-preview", isolatedSessionPreview),
            ("autosuggestion", autosuggestion),
            ("session-restore", sessionRestore),
            ("agent-api", agentApi),
        ]
    }
}
