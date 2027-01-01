import AppKit
import SwiftUI

// MARK: - Keybinding Domain Model

enum TerminalKeybindGroup: String, CaseIterable, Identifiable, Sendable {
    case tabs
    case splits
    case view
    case navigation
    case tools

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .tabs: return "keybind_group_tabs"
        case .splits: return "keybind_group_splits"
        case .view: return "keybind_group_view"
        case .navigation: return "keybind_group_navigation"
        case .tools: return "keybind_group_tools"
        }
    }

    var icon: String {
        switch self {
        case .tabs: return "macwindow.on.rectangle"
        case .splits: return "rectangle.split.2x1"
        case .view: return "textformat.size"
        case .navigation: return "arrow.up.arrow.down"
        case .tools: return "wrench.and.screwdriver"
        }
    }
}

/// User override state for a managed Ghostty keybinding action.
/// Absence from `TerminalSettingsValues.keybinds` means "use Ghostty default".
enum TerminalKeybindOverride: Equatable, Hashable, Sendable {
    case custom(String)
    case disabled
}

struct TerminalKeybindSpec: Identifiable, Equatable, Sendable {
    let action: String
    let aliases: [String]
    let group: TerminalKeybindGroup
    let titleKey: String
    /// Default macOS Ghostty trigger(s) for this action. The first entry is
    /// displayed as the primary default; all entries are unbound when the user
    /// overrides or disables the action so the old default no longer fires.
    let defaultTriggers: [String]
    /// Whether this action commonly benefits from Ghostty's `global:` prefix
    /// (such as toggling the Quick Terminal from any application).
    let supportsGlobal: Bool
    let searchKeywords: [String]

    var id: String { action }
    var primaryDefaultTrigger: String? { defaultTriggers.first }
}

// MARK: - Curated macOS Ghostty Keybind Catalog

enum TerminalKeybindCatalog {
    static let all: [TerminalKeybindSpec] = [
        // Tabs & Windows
        TerminalKeybindSpec(
            action: "new_tab",
            aliases: [],
            group: .tabs,
            titleKey: "keybind_action_new_tab",
            defaultTriggers: ["super+t"],
            supportsGlobal: false,
            searchKeywords: ["tab", "new", "新建", "标签页"]
        ),
        TerminalKeybindSpec(
            action: "previous_tab",
            aliases: [],
            group: .tabs,
            titleKey: "keybind_action_previous_tab",
            defaultTriggers: ["super+shift+["],
            supportsGlobal: false,
            searchKeywords: ["tab", "previous", "prev", "switch", "切换", "上一个", "标签页"]
        ),
        TerminalKeybindSpec(
            action: "next_tab",
            aliases: [],
            group: .tabs,
            titleKey: "keybind_action_next_tab",
            defaultTriggers: ["super+shift+]"],
            supportsGlobal: false,
            searchKeywords: ["tab", "next", "switch", "切换", "下一个", "标签页"]
        ),
        TerminalKeybindSpec(
            action: "move_tab:-1",
            aliases: [],
            group: .tabs,
            titleKey: "keybind_action_move_tab_left",
            defaultTriggers: [],
            supportsGlobal: false,
            searchKeywords: ["tab", "move", "reorder", "left", "移动", "左移", "标签页"]
        ),
        TerminalKeybindSpec(
            action: "move_tab:1",
            aliases: [],
            group: .tabs,
            titleKey: "keybind_action_move_tab_right",
            defaultTriggers: [],
            supportsGlobal: false,
            searchKeywords: ["tab", "move", "reorder", "right", "移动", "右移", "标签页"]
        ),
        TerminalKeybindSpec(
            action: "close_surface",
            aliases: [],
            group: .tabs,
            titleKey: "keybind_action_close_surface",
            defaultTriggers: ["super+w"],
            supportsGlobal: false,
            searchKeywords: ["close", "pane", "surface", "tab", "关闭", "分屏", "标签"]
        ),
        TerminalKeybindSpec(
            action: "close_tab:this",
            aliases: ["close_tab"],
            group: .tabs,
            titleKey: "keybind_action_close_tab",
            defaultTriggers: ["super+alt+w"],
            supportsGlobal: false,
            searchKeywords: ["close", "tab", "关闭", "标签页"]
        ),
        TerminalKeybindSpec(
            action: "new_window",
            aliases: [],
            group: .tabs,
            titleKey: "keybind_action_new_window",
            defaultTriggers: ["super+n"],
            supportsGlobal: false,
            searchKeywords: ["window", "new", "新建", "窗口"]
        ),
        TerminalKeybindSpec(
            action: "toggle_fullscreen",
            aliases: [],
            group: .tabs,
            titleKey: "keybind_action_toggle_fullscreen",
            defaultTriggers: ["super+enter"],
            supportsGlobal: false,
            searchKeywords: ["fullscreen", "window", "全屏", "窗口"]
        ),
        TerminalKeybindSpec(
            action: "prompt_tab_title",
            aliases: [],
            group: .tabs,
            titleKey: "keybind_action_rename_tab",
            defaultTriggers: [],
            supportsGlobal: false,
            searchKeywords: ["rename", "title", "tab", "重命名", "标题", "标签页"]
        ),

        // Splits
        TerminalKeybindSpec(
            action: "new_split:right",
            aliases: [],
            group: .splits,
            titleKey: "keybind_action_split_right",
            defaultTriggers: ["super+d"],
            supportsGlobal: false,
            searchKeywords: ["split", "vertical", "right", "分屏", "向右"]
        ),
        TerminalKeybindSpec(
            action: "new_split:down",
            aliases: [],
            group: .splits,
            titleKey: "keybind_action_split_down",
            defaultTriggers: ["super+shift+d"],
            supportsGlobal: false,
            searchKeywords: ["split", "horizontal", "down", "分屏", "向下"]
        ),
        TerminalKeybindSpec(
            action: "goto_split:previous",
            aliases: [],
            group: .splits,
            titleKey: "keybind_action_goto_split_previous",
            defaultTriggers: ["super+["],
            supportsGlobal: false,
            searchKeywords: ["split", "focus", "previous", "切换", "分屏", "上一个"]
        ),
        TerminalKeybindSpec(
            action: "goto_split:next",
            aliases: [],
            group: .splits,
            titleKey: "keybind_action_goto_split_next",
            defaultTriggers: ["super+]"],
            supportsGlobal: false,
            searchKeywords: ["split", "focus", "next", "切换", "分屏", "下一个"]
        ),
        TerminalKeybindSpec(
            action: "goto_split:left",
            aliases: [],
            group: .splits,
            titleKey: "keybind_action_goto_split_left",
            defaultTriggers: ["super+alt+arrow_left"],
            supportsGlobal: false,
            searchKeywords: ["split", "focus", "left", "聚焦", "左", "分屏"]
        ),
        TerminalKeybindSpec(
            action: "goto_split:right",
            aliases: [],
            group: .splits,
            titleKey: "keybind_action_goto_split_right",
            defaultTriggers: ["super+alt+arrow_right"],
            supportsGlobal: false,
            searchKeywords: ["split", "focus", "right", "聚焦", "右", "分屏"]
        ),
        TerminalKeybindSpec(
            action: "goto_split:up",
            aliases: [],
            group: .splits,
            titleKey: "keybind_action_goto_split_up",
            defaultTriggers: ["super+alt+arrow_up"],
            supportsGlobal: false,
            searchKeywords: ["split", "focus", "up", "聚焦", "上", "分屏"]
        ),
        TerminalKeybindSpec(
            action: "goto_split:down",
            aliases: [],
            group: .splits,
            titleKey: "keybind_action_goto_split_down",
            defaultTriggers: ["super+alt+arrow_down"],
            supportsGlobal: false,
            searchKeywords: ["split", "focus", "down", "聚焦", "下", "分屏"]
        ),
        TerminalKeybindSpec(
            action: "toggle_split_zoom",
            aliases: [],
            group: .splits,
            titleKey: "keybind_action_toggle_split_zoom",
            defaultTriggers: ["super+shift+enter"],
            supportsGlobal: false,
            searchKeywords: ["split", "zoom", "maximize", "放大", "最大化", "分屏"]
        ),
        TerminalKeybindSpec(
            action: "equalize_splits",
            aliases: [],
            group: .splits,
            titleKey: "keybind_action_equalize_splits",
            defaultTriggers: ["super+ctrl+equal"],
            supportsGlobal: false,
            searchKeywords: ["split", "equalize", "balance", "均分", "分屏"]
        ),

        // View & Font
        TerminalKeybindSpec(
            action: "increase_font_size:1",
            aliases: ["increase_font_size"],
            group: .view,
            titleKey: "keybind_action_increase_font",
            defaultTriggers: ["super+equal", "super++"],
            supportsGlobal: false,
            searchKeywords: ["font", "zoom", "increase", "larger", "字体", "放大"]
        ),
        TerminalKeybindSpec(
            action: "decrease_font_size:1",
            aliases: ["decrease_font_size"],
            group: .view,
            titleKey: "keybind_action_decrease_font",
            defaultTriggers: ["super+-"],
            supportsGlobal: false,
            searchKeywords: ["font", "zoom", "decrease", "smaller", "字体", "缩小"]
        ),
        TerminalKeybindSpec(
            action: "reset_font_size",
            aliases: [],
            group: .view,
            titleKey: "keybind_action_reset_font",
            defaultTriggers: ["super+0"],
            supportsGlobal: false,
            searchKeywords: ["font", "reset", "default", "字体", "重置"]
        ),
        TerminalKeybindSpec(
            action: "clear_screen",
            aliases: [],
            group: .view,
            titleKey: "keybind_action_clear_screen",
            defaultTriggers: ["super+k"],
            supportsGlobal: false,
            searchKeywords: ["clear", "screen", "scrollback", "清屏"]
        ),
        TerminalKeybindSpec(
            action: "start_search",
            aliases: [],
            group: .view,
            titleKey: "keybind_action_find",
            defaultTriggers: ["super+f"],
            supportsGlobal: false,
            searchKeywords: ["find", "search", "查找", "搜索"]
        ),

        // Navigation & Prompts
        TerminalKeybindSpec(
            action: "jump_to_prompt:-1",
            aliases: [],
            group: .navigation,
            titleKey: "keybind_action_prev_prompt",
            defaultTriggers: ["super+arrow_up"],
            supportsGlobal: false,
            searchKeywords: ["prompt", "jump", "previous", "up", "提示符", "上一条命令"]
        ),
        TerminalKeybindSpec(
            action: "jump_to_prompt:1",
            aliases: [],
            group: .navigation,
            titleKey: "keybind_action_next_prompt",
            defaultTriggers: ["super+arrow_down"],
            supportsGlobal: false,
            searchKeywords: ["prompt", "jump", "next", "down", "提示符", "下一条命令"]
        ),
        TerminalKeybindSpec(
            action: "scroll_to_top",
            aliases: [],
            group: .navigation,
            titleKey: "keybind_action_scroll_top",
            defaultTriggers: ["super+home"],
            supportsGlobal: false,
            searchKeywords: ["scroll", "top", "home", "顶部", "滚动"]
        ),
        TerminalKeybindSpec(
            action: "scroll_to_bottom",
            aliases: [],
            group: .navigation,
            titleKey: "keybind_action_scroll_bottom",
            defaultTriggers: ["super+end"],
            supportsGlobal: false,
            searchKeywords: ["scroll", "bottom", "end", "底部", "滚动"]
        ),

        // Tools & Quick Terminal
        TerminalKeybindSpec(
            action: "toggle_command_palette",
            aliases: [],
            group: .tools,
            titleKey: "keybind_action_command_palette",
            defaultTriggers: ["super+shift+p"],
            supportsGlobal: false,
            searchKeywords: ["command", "palette", "命令面板"]
        ),
        TerminalKeybindSpec(
            action: "toggle_quick_terminal",
            aliases: [],
            group: .tools,
            titleKey: "keybind_action_quick_terminal",
            defaultTriggers: [],
            supportsGlobal: true,
            searchKeywords: ["quick", "terminal", "dropdown", "global", "快速终端", "下拉终端", "全局"]
        ),
        TerminalKeybindSpec(
            action: "reload_config",
            aliases: [],
            group: .tools,
            titleKey: "keybind_action_reload_config",
            defaultTriggers: ["super+shift+,"],
            supportsGlobal: false,
            searchKeywords: ["reload", "config", "重载", "配置"]
        ),
        TerminalKeybindSpec(
            action: "inspector:toggle",
            aliases: [],
            group: .tools,
            titleKey: "keybind_action_inspector",
            defaultTriggers: ["super+alt+i"],
            supportsGlobal: false,
            searchKeywords: ["inspector", "debug", "检查器", "调试"]
        ),
    ]

    static let byAction: [String: TerminalKeybindSpec] = {
        var map: [String: TerminalKeybindSpec] = [:]
        for spec in all {
            map[spec.action] = spec
            for alias in spec.aliases {
                map[alias] = spec
            }
        }
        return map
    }()

    static func spec(forAction action: String) -> TerminalKeybindSpec? {
        byAction[action.trimmingCharacters(in: .whitespacesAndNewlines)]
    }

    static func specs(for group: TerminalKeybindGroup) -> [TerminalKeybindSpec] {
        all.filter { $0.group == group }
    }

    /// Maps normalized default trigger keys (ignoring prefix flags) to the
    /// managed spec that owns that default on macOS.
    static let specByNormalizedDefaultTrigger: [String: TerminalKeybindSpec] = {
        var map: [String: TerminalKeybindSpec] = [:]
        for spec in all {
            for trigger in spec.defaultTriggers {
                if let normalized = GhosttyKeybindSyntax.normalizedSignature(of: trigger) {
                    map[normalized] = spec
                }
            }
        }
        return map
    }()
}

// MARK: - Ghostty Keybind Syntax Parser, Normalizer & Formatter

enum GhosttyKeybindSyntax {
    struct ParsedTrigger: Equatable, Sendable {
        var prefixes: [String] // e.g. ["global", "unconsumed"]
        var ctrl: Bool = false
        var alt: Bool = false
        var shift: Bool = false
        var superKey: Bool = false
        var key: String // canonical Ghostty key token

        var isGlobal: Bool {
            prefixes.contains("global")
        }

        /// Canonical Ghostty trigger string (without action), e.g. `super+shift+[`
        /// or `global:alt+space`.
        var canonicalString: String {
            let combo = comboSignature
            if prefixes.isEmpty { return combo }
            return prefixes.joined(separator: ":") + ":" + combo
        }

        /// Modifier + key signature without prefixes, ordered to match Ghostty's
        /// macOS config conventions (`super` -> `ctrl` -> `alt` -> `shift`).
        var comboSignature: String {
            var parts: [String] = []
            if superKey { parts.append("super") }
            if ctrl { parts.append("ctrl") }
            if alt { parts.append("alt") }
            if shift { parts.append("shift") }
            parts.append(key)
            return parts.joined(separator: "+")
        }

        /// Human-readable macOS shortcut representation, e.g. `⇧⌘[`, `⌥⌘←`.
        var displayString: String {
            var out = ""
            if ctrl { out += "⌃" }
            if alt { out += "⌥" }
            if shift { out += "⇧" }
            if superKey { out += "⌘" }
            out += GhosttyKeybindSyntax.displayLabel(forCanonicalKey: key)
            return out
        }

        func withGlobal(_ enabled: Bool) -> ParsedTrigger {
            var copy = self
            copy.prefixes.removeAll { $0 == "global" }
            if enabled {
                copy.prefixes.insert("global", at: 0)
            }
            return copy
        }
    }

    /// Splits a raw `keybind` value (`<trigger>=<action>`) while correctly
    /// handling triggers whose key itself is `=` (e.g. `super+==increase_font_size:1`
    /// or `==text:=`). Returns `nil` for `clear`, empty, or malformed lines.
    static func splitTriggerAndAction(_ rawValue: String) -> (trigger: String, action: String)? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "clear" else { return nil }

        // If `==` appears (e.g. `super+==increase_font_size:1` or `==ignore`),
        // the first `=` is the key and the second `=` separates trigger and action.
        if let doubleEq = trimmed.range(of: "==") {
            let triggerEnd = trimmed.index(after: doubleEq.lowerBound)
            let actionStart = doubleEq.upperBound
            let trigger = String(trimmed[..<triggerEnd]).trimmingCharacters(in: .whitespaces)
            let action = String(trimmed[actionStart...]).trimmingCharacters(in: .whitespaces)
            guard !trigger.isEmpty, !action.isEmpty else { return nil }
            return (trigger, action)
        }

        guard let eq = trimmed.firstIndex(of: "=") else { return nil }
        let trigger = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
        let action = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        guard !trigger.isEmpty, !action.isEmpty else { return nil }
        return (trigger, action)
    }

    /// Returns true if the trigger represents a multi-stroke chord sequence
    /// (`ctrl+a>n`), key table (`table/ctrl+a`), or `chain` action.
    static func isComplexTrigger(_ trigger: String) -> Bool {
        if trigger == "chain" || trigger.contains(">") { return true }
        // Key table syntax: `table_name/trigger` (excluding literal `/` key).
        if let slash = trigger.firstIndex(of: "/"),
           slash != trigger.index(before: trigger.endIndex),
           slash != trigger.startIndex {
            let before = trigger[..<slash]
            if !before.hasSuffix("+") && !before.hasSuffix(":") {
                return true
            }
        }
        return false
    }

    /// Parses a single Ghostty trigger string into a canonical `ParsedTrigger`.
    static func parseTrigger(_ rawTrigger: String) -> ParsedTrigger? {
        var remainder = rawTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remainder.isEmpty, !isComplexTrigger(remainder) else { return nil }

        let allowedPrefixes: Set<String> = ["global", "all", "unconsumed", "performable"]
        var prefixes: [String] = []
        while let colon = remainder.firstIndex(of: ":") {
            let candidate = String(remainder[..<colon]).lowercased()
            if allowedPrefixes.contains(candidate) {
                if !prefixes.contains(candidate) {
                    prefixes.append(candidate)
                }
                remainder = String(remainder[remainder.index(after: colon)...])
            } else {
                break
            }
        }

        guard !remainder.isEmpty else { return nil }

        var parsed = ParsedTrigger(prefixes: prefixes, key: "")
        var tokens: [String] = []

        // Split on `+` while preserving trailing literal `+` (e.g. `super++` -> ["super", "+"]).
        var idx = remainder.startIndex
        while idx < remainder.endIndex {
            if let plus = remainder[idx...].firstIndex(of: "+") {
                let part = String(remainder[idx..<plus])
                if part.isEmpty {
                    tokens.append("+")
                } else {
                    tokens.append(part)
                }
                idx = remainder.index(after: plus)
                if idx == remainder.endIndex {
                    tokens.append("+")
                }
            } else {
                tokens.append(String(remainder[idx...]))
                break
            }
        }

        var keyToken: String?
        for token in tokens {
            let lower = token.lowercased()
            switch lower {
            case "ctrl", "control":
                parsed.ctrl = true
            case "alt", "opt", "option":
                parsed.alt = true
            case "shift":
                parsed.shift = true
            case "super", "cmd", "command":
                parsed.superKey = true
            default:
                guard keyToken == nil else { return nil }
                keyToken = canonicalizeKeyToken(token)
            }
        }

        guard let resolvedKey = keyToken, !resolvedKey.isEmpty else { return nil }
        parsed.key = resolvedKey
        return parsed
    }

    static func normalizedSignature(of rawTrigger: String) -> String? {
        parseTrigger(rawTrigger)?.comboSignature
    }

    static func displayString(for rawTrigger: String) -> String {
        if let parsed = parseTrigger(rawTrigger) {
            return parsed.displayString
        }
        return rawTrigger
    }

    static func isGlobalTrigger(_ rawTrigger: String) -> Bool {
        parseTrigger(rawTrigger)?.isGlobal ?? false
    }

    static func toggleGlobal(in rawTrigger: String, enabled: Bool) -> String {
        guard let parsed = parseTrigger(rawTrigger) else { return rawTrigger }
        return parsed.withGlobal(enabled).canonicalString
    }

    /// Converts a macOS keyDown `NSEvent` into a canonical Ghostty trigger.
    /// Returns `nil` for bare modifier presses or unsupported keys.
    static func trigger(from event: NSEvent, preserveGlobal: Bool = false) -> ParsedTrigger? {
        guard let key = canonicalKey(forKeyCode: event.keyCode, event: event) else { return nil }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])

        // Require at least one primary modifier (⌘/⌃/⌥) or Shift with a
        // function/navigation key so ordinary typing isn't accidentally captured.
        let hasPrimaryModifier = flags.contains(.command) || flags.contains(.control) || flags.contains(.option)
        let isFunctionOrNav = Self.functionOrNavigationKeys.contains(key)
        guard hasPrimaryModifier || (flags.contains(.shift) && isFunctionOrNav) || isFunctionKey(key) else {
            return nil
        }

        return ParsedTrigger(
            prefixes: preserveGlobal ? ["global"] : [],
            ctrl: flags.contains(.control),
            alt: flags.contains(.option),
            shift: flags.contains(.shift),
            superKey: flags.contains(.command),
            key: key
        )
    }

    /// Computes conflicts among all active managed keybinds. Returns a map from
    /// `spec.action` to the list of OTHER `TerminalKeybindSpec`s sharing the
    /// exact same effective trigger signature.
    static func conflicts(
        for overrides: [String: TerminalKeybindOverride]
    ) -> [String: [TerminalKeybindSpec]] {
        var actionsBySignature: [String: [TerminalKeybindSpec]] = [:]
        for spec in TerminalKeybindCatalog.all {
            let effectiveTrigger: String?
            switch overrides[spec.action] {
            case .custom(let custom):
                effectiveTrigger = custom
            case .disabled:
                effectiveTrigger = nil
            case nil:
                effectiveTrigger = spec.primaryDefaultTrigger
            }
            guard let effectiveTrigger,
                  let signature = normalizedSignature(of: effectiveTrigger) else {
                continue
            }
            actionsBySignature[signature, default: []].append(spec)
        }

        var result: [String: [TerminalKeybindSpec]] = [:]
        for specs in actionsBySignature.values where specs.count > 1 {
            for spec in specs {
                result[spec.action] = specs.filter { $0.action != spec.action }
            }
        }
        return result
    }

    // MARK: - Key Token Mapping

    private static let functionOrNavigationKeys: Set<String> = [
        "arrow_left", "arrow_right", "arrow_up", "arrow_down",
        "home", "end", "page_up", "page_down",
        "tab", "enter", "backspace", "delete", "escape",
        "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12",
    ]

    private static func isFunctionKey(_ key: String) -> Bool {
        key.hasPrefix("f") && Int(key.dropFirst()) != nil
    }

    private static func canonicalizeKeyToken(_ raw: String) -> String {
        var token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.lowercased().hasPrefix("physical:") {
            token = String(token.dropFirst("physical:".count))
        }
        let lower = token.lowercased()
        switch lower {
        case "left", "arrowleft": return "arrow_left"
        case "right", "arrowright": return "arrow_right"
        case "up", "arrowup": return "arrow_up"
        case "down", "arrowdown": return "arrow_down"
        case "return": return "enter"
        case "esc": return "escape"
        case "left_bracket", "bracket_left", "bracketleft": return "["
        case "right_bracket", "bracket_right", "bracketright": return "]"
        case "grave_accent", "`": return "backquote"
        case "=", "equal": return "equal"
        case "plus": return "+"
        case "minus": return "-"
        case "comma": return ","
        case "period": return "."
        case "slash": return "/"
        case "backslash": return "\\"
        case "semicolon": return ";"
        case "quote", "apostrophe": return "'"
        case "zero", "digit_0": return "0"
        case "one", "digit_1": return "1"
        case "two", "digit_2": return "2"
        case "three", "digit_3": return "3"
        case "four", "digit_4": return "4"
        case "five", "digit_5": return "5"
        case "six", "digit_6": return "6"
        case "seven", "digit_7": return "7"
        case "eight", "digit_8": return "8"
        case "nine", "digit_9": return "9"
        case "pageup": return "page_up"
        case "pagedown": return "page_down"
        default:
            if lower.hasPrefix("key_"), lower.count == 5 {
                return String(lower.dropFirst(4))
            }
            if token.count == 1 {
                return lower
            }
            return lower
        }
    }

    private static func canonicalKey(forKeyCode keyCode: UInt16, event: NSEvent) -> String? {
        if let mapped = keyCodeToGhosttyKey[Int(keyCode)] {
            return mapped
        }
        if let chars = event.charactersIgnoringModifiers?.lowercased(), chars.count == 1 {
            return canonicalizeKeyToken(chars)
        }
        return nil
    }

    private static let keyCodeToGhosttyKey: [Int: String] = [
        // Letters (US ANSI keycodes)
        0: "a", 11: "b", 8: "c", 2: "d", 14: "e", 3: "f", 5: "g", 4: "h",
        34: "i", 38: "j", 40: "k", 37: "l", 46: "m", 45: "n", 31: "o", 35: "p",
        12: "q", 15: "r", 1: "s", 17: "t", 32: "u", 9: "v", 13: "w", 7: "x",
        16: "y", 6: "z",
        // Digits
        29: "0", 18: "1", 19: "2", 20: "3", 21: "4",
        23: "5", 22: "6", 26: "7", 28: "8", 25: "9",
        // Punctuation (uses unshifted key so Shift+[ records `shift+[`, matching Ghostty)
        33: "[", 30: "]", 43: ",", 47: ".", 44: "/",
        41: ";", 39: "'", 27: "-", 24: "equal", 42: "\\", 50: "backquote",
        // Special & Navigation
        36: "enter", 48: "tab", 49: "space", 51: "backspace", 53: "escape", 117: "delete",
        123: "arrow_left", 124: "arrow_right", 125: "arrow_down", 126: "arrow_up",
        115: "home", 119: "end", 116: "page_up", 121: "page_down",
        // Function keys
        122: "f1", 120: "f2", 99: "f3", 118: "f4",
        96: "f5", 97: "f6", 98: "f7", 100: "f8",
        101: "f9", 109: "f10", 103: "f11", 111: "f12",
    ]

    static func displayLabel(forCanonicalKey key: String) -> String {
        switch key {
        case "arrow_left": return "←"
        case "arrow_right": return "→"
        case "arrow_up": return "↑"
        case "arrow_down": return "↓"
        case "enter": return "↩"
        case "tab": return "⇥"
        case "space": return "Space"
        case "backspace": return "⌫"
        case "delete": return "⌦"
        case "escape": return "⎋"
        case "home": return "↖"
        case "end": return "↘"
        case "page_up": return "⇞"
        case "page_down": return "⇟"
        case "backquote": return "`"
        case "equal": return "="
        default:
            if key.count == 1 { return key.uppercased() }
            if key.hasPrefix("f"), Int(key.dropFirst()) != nil {
                return key.uppercased()
            }
            return key
        }
    }
}

// MARK: - Inline Ghostty Shortcut Recorder Button

/// Native keycap-style recorder pill that captures a macOS key combination and
/// converts it to a valid Ghostty `keybind` trigger string. Pressing `Esc`
/// cancels recording; pressing bare `⌫` / `⌦` unbinds (disables) the shortcut.
struct GhosttyKeybindRecorderButton: View {
    let displayText: String
    let isDefault: Bool
    let isDisabled: Bool
    let hasConflict: Bool
    let isRecording: Bool
    let recordingHint: String
    let preserveGlobalOnRecord: Bool
    let onStartRecording: () -> Void
    let onStopRecording: () -> Void
    let onRecordTrigger: (String) -> Void
    let onClearBinding: () -> Void

    var body: some View {
        Button {
            if isRecording {
                onStopRecording()
            } else {
                onStartRecording()
            }
        } label: {
            HStack(spacing: 4) {
                if isRecording {
                    Circle()
                        .fill(AdeckHighlight.accent)
                        .frame(width: 6, height: 6)
                    Text(recordingHint)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AdeckHighlight.foreground)
                } else {
                    Text(displayText)
                        .font(.system(size: 11.5, weight: isDefault ? .regular : .semibold, design: .monospaced))
                        .foregroundStyle(textColor)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .frame(minWidth: 72)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(backgroundColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(borderColor, lineWidth: isRecording ? 1.5 : 1)
            )
        }
        .buttonStyle(.plain)
        .background(
            GhosttyKeyEventMonitorHost(
                isActive: isRecording,
                preserveGlobal: preserveGlobalOnRecord,
                onCancel: onStopRecording,
                onClear: onClearBinding,
                onCapture: onRecordTrigger
            )
        )
    }

    private var textColor: Color {
        if hasConflict { return .orange }
        if isDisabled { return .secondary }
        if isDefault { return .secondary }
        return .primary
    }

    private var backgroundColor: Color {
        if isRecording { return AdeckHighlight.accent.opacity(0.14) }
        if hasConflict { return Color.orange.opacity(0.12) }
        if isDisabled { return Color.secondary.opacity(0.06) }
        if isDefault { return Color.primary.opacity(0.04) }
        return AdeckHighlight.accent.opacity(0.11)
    }

    private var borderColor: Color {
        if isRecording { return AdeckHighlight.accent.opacity(0.75) }
        if hasConflict { return Color.orange.opacity(0.6) }
        if isDisabled { return Color.secondary.opacity(0.20) }
        if isDefault { return Color.primary.opacity(0.10) }
        return AdeckHighlight.accent.opacity(0.38)
    }
}

private struct GhosttyKeyEventMonitorHost: NSViewRepresentable {
    let isActive: Bool
    let preserveGlobal: Bool
    let onCancel: () -> Void
    let onClear: () -> Void
    let onCapture: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.parent = self
        if isActive {
            context.coordinator.startMonitoring()
        } else {
            context.coordinator.stopMonitoring()
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    final class Coordinator {
        var parent: GhosttyKeyEventMonitorHost
        private var monitor: Any?

        init(_ parent: GhosttyKeyEventMonitorHost) {
            self.parent = parent
        }

        deinit {
            stopMonitoring()
        }

        func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
                guard let self, self.parent.isActive else { return event }
                let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])

                // Bare Escape cancels recording cleanly.
                if event.keyCode == 53 && flags.isEmpty {
                    self.parent.onCancel()
                    return nil
                }
                // Bare Backspace or Forward Delete clears/unbinds the shortcut.
                if (event.keyCode == 51 || event.keyCode == 117) && flags.isEmpty {
                    self.parent.onClear()
                    return nil
                }

                if let parsed = GhosttyKeybindSyntax.trigger(
                    from: event,
                    preserveGlobal: self.parent.preserveGlobal
                ) {
                    self.parent.onCapture(parsed.canonicalString)
                    return nil
                }
                return nil
            }
        }

        func stopMonitoring() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}
