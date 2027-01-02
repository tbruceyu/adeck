import AppKit
import SwiftUI

// MARK: - Theme Palette Parsing

/// Lightweight color palette parsed from a Ghostty theme file for live Settings
/// previews and theme swatch chips.
struct TerminalThemePalette: Equatable, Sendable {
    let backgroundHex: String
    let foregroundHex: String
    let cursorHex: String
    let accentGreenHex: String
    let accentBlueHex: String
    let accentYellowHex: String
    let accentPurpleHex: String
    let accentCyanHex: String
    let accentRedHex: String

    static let defaultDark = TerminalThemePalette(
        backgroundHex: "#1b1e28",
        foregroundHex: "#e4e7f0",
        cursorHex: "#89b4fa",
        accentGreenHex: "#a6e3a1",
        accentBlueHex: "#89b4fa",
        accentYellowHex: "#f9e2af",
        accentPurpleHex: "#cba6f7",
        accentCyanHex: "#94e2d5",
        accentRedHex: "#f38ba8"
    )

    static let defaultLight = TerminalThemePalette(
        backgroundHex: "#f7f8fa",
        foregroundHex: "#24292f",
        cursorHex: "#0969da",
        accentGreenHex: "#1a7f37",
        accentBlueHex: "#0969da",
        accentYellowHex: "#9a6700",
        accentPurpleHex: "#8250df",
        accentCyanHex: "#1b7c83",
        accentRedHex: "#cf222e"
    )

    var background: Color { Color(hexString: backgroundHex) ?? Color(white: 0.11) }
    var foreground: Color { Color(hexString: foregroundHex) ?? .white }
    var cursor: Color { Color(hexString: cursorHex) ?? AdeckHighlight.accent }
    var green: Color { Color(hexString: accentGreenHex) ?? .green }
    var blue: Color { Color(hexString: accentBlueHex) ?? .blue }
    var yellow: Color { Color(hexString: accentYellowHex) ?? .yellow }
    var purple: Color { Color(hexString: accentPurpleHex) ?? .purple }
    var cyan: Color { Color(hexString: accentCyanHex) ?? .cyan }
    var red: Color { Color(hexString: accentRedHex) ?? .red }

    var swatchColors: [Color] {
        [red, green, yellow, blue, purple, cyan]
    }

    /// Uses the same sRGB luminance threshold (`> 0.5`) as `NSColor.isLightColor`
    /// so UI previews match how Ghostty / macOS windows resolve light vs dark chrome.
    var isLight: Bool {
        guard let (r, g, b) = Self.rgbComponents(from: backgroundHex) else { return false }
        return (0.299 * r) + (0.587 * g) + (0.114 * b) > 0.5
    }

    /// Returns `true` when the expression specifies separate light/dark themes
    /// (e.g. `light:Catppuccin Latte,dark:Catppuccin Mocha`).
    static func isConditionalExpression(_ expression: String) -> Bool {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.contains("light:") || trimmed.contains("dark:")
    }

    private static func rgbComponents(from hexString: String) -> (Double, Double, Double)? {
        let raw = hexString.hasPrefix("#") ? String(hexString.dropFirst()) : hexString
        guard raw.count == 6, let value = UInt64(raw, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return (r, g, b)
    }

    /// Parses a Ghostty theme file's `background`, `foreground`, `cursor-color`,
    /// and `palette = N=#rrggbb` lines.
    static func parse(contents: String) -> TerminalThemePalette {
        var bg = defaultDark.backgroundHex
        var fg = defaultDark.foregroundHex
        var cursor: String?
        var ansi: [Int: String] = [:]

        for rawLine in contents.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"),
                  let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)

            switch key {
            case "background":
                if let hex = normalizedHex(value) { bg = hex }
            case "foreground":
                if let hex = normalizedHex(value) { fg = hex }
            case "cursor-color":
                if let hex = normalizedHex(value) { cursor = hex }
            case "palette":
                if let palEq = value.firstIndex(of: "="),
                   let idx = Int(value[..<palEq].trimmingCharacters(in: .whitespaces)),
                   let hex = normalizedHex(String(value[value.index(after: palEq)...])) {
                    ansi[idx] = hex
                }
            default:
                break
            }
        }

        return TerminalThemePalette(
            backgroundHex: bg,
            foregroundHex: fg,
            cursorHex: cursor ?? fg,
            accentGreenHex: ansi[2] ?? ansi[10] ?? defaultDark.accentGreenHex,
            accentBlueHex: ansi[4] ?? ansi[12] ?? defaultDark.accentBlueHex,
            accentYellowHex: ansi[3] ?? ansi[11] ?? defaultDark.accentYellowHex,
            accentPurpleHex: ansi[5] ?? ansi[13] ?? defaultDark.accentPurpleHex,
            accentCyanHex: ansi[6] ?? ansi[14] ?? defaultDark.accentCyanHex,
            accentRedHex: ansi[1] ?? ansi[9] ?? defaultDark.accentRedHex
        )
    }

    /// Extracts the concrete theme name from either a single name or Ghostty's
    /// `light:Theme A,dark:Theme B` conditional expression.
    static func resolveThemeName(
        from expression: String,
        preferDark: Bool
    ) -> String {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard trimmed.contains("light:") || trimmed.contains("dark:") else {
            return trimmed
        }
        var lightName: String?
        var darkName: String?
        for part in trimmed.split(separator: ",") {
            let segment = part.trimmingCharacters(in: .whitespaces)
            if segment.hasPrefix("light:") {
                lightName = String(segment.dropFirst("light:".count)).trimmingCharacters(in: .whitespaces)
            } else if segment.hasPrefix("dark:") {
                darkName = String(segment.dropFirst("dark:".count)).trimmingCharacters(in: .whitespaces)
            }
        }
        if preferDark {
            return darkName ?? lightName ?? ""
        }
        return lightName ?? darkName ?? ""
    }

    private static func normalizedHex(_ raw: String) -> String? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let hex = cleaned.hasPrefix("#") ? String(cleaned.dropFirst()) : cleaned
        guard hex.count == 6, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        return "#\(hex)"
    }
}

/// Bounded in-memory theme file discovery and palette cache.
@MainActor
final class TerminalThemeCatalog {
    static let shared = TerminalThemeCatalog()

    private let maxCacheEntries = 96
    private var paletteCache: [String: TerminalThemePalette] = [:]
    private var cacheOrder: [String] = []

    func themeDirectories(configPath: String) -> [URL] {
        var directories: [URL] = []
        if !configPath.isEmpty {
            directories.append(
                URL(fileURLWithPath: configPath)
                    .deletingLastPathComponent()
                    .appendingPathComponent("themes", isDirectory: true)
            )
        }
        if let resources = Bundle.main.resourceURL {
            directories.append(resources.appendingPathComponent("ghostty/themes", isDirectory: true))
            directories.append(resources.appendingPathComponent("themes", isDirectory: true))
        }
        return directories
    }

    func discoverThemes(configPath: String) -> [String] {
        var names = Set<String>()
        for directory in themeDirectories(configPath: configPath) {
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in urls where url.lastPathComponent != ".DS_Store" {
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if values?.isRegularFile == true || values?.isSymbolicLink == true {
                    names.insert(url.lastPathComponent)
                }
            }
        }
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    func themeFileURL(for resolvedThemeName: String, configPath: String) -> URL? {
        let trimmed = resolvedThemeName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidateURLs: [URL]
        if trimmed.hasPrefix("/") {
            candidateURLs = [URL(fileURLWithPath: trimmed)]
        } else {
            candidateURLs = themeDirectories(configPath: configPath).map {
                $0.appendingPathComponent(trimmed)
            }
        }
        return candidateURLs.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    func palette(
        for themeExpression: String,
        configPath: String,
        preferDark: Bool
    ) -> TerminalThemePalette {
        let resolved = TerminalThemePalette.resolveThemeName(
            from: themeExpression,
            preferDark: preferDark
        )
        guard !resolved.isEmpty else {
            return .defaultDark
        }

        let cacheKey = "\(configPath)|\(resolved)"
        if let cached = paletteCache[cacheKey] {
            return cached
        }

        if let url = themeFileURL(for: resolved, configPath: configPath),
           let content = try? String(contentsOf: url, encoding: .utf8) {
            let parsed = TerminalThemePalette.parse(contents: content)
            insertCache(key: cacheKey, palette: parsed)
            return parsed
        }

        return preferDark ? .defaultDark : .defaultLight
    }

    enum ThemeGalleryFilter: String, CaseIterable {
        case all
        case dark
        case light
    }

    struct CuratedThemePreset: Identifiable, Equatable {
        let id: String
        let value: String
        let title: String
        let isAdaptive: Bool
        let lightThemeName: String?
        let darkThemeName: String?
    }

    private static let adaptivePairs: [(light: String, dark: String)] = [
        ("Catppuccin Latte", "Catppuccin Mocha"),
        ("GitHub Light Default", "GitHub Dark Default"),
        ("TokyoNight Day", "TokyoNight"),
        ("Atom One Light", "Atom One Dark"),
        ("iTerm2 Solarized Light", "iTerm2 Solarized Dark"),
    ]

    private static let featuredDarkNames: [String] = [
        "TokyoNight",
        "Catppuccin Mocha",
        "Dracula",
        "Nord",
        "Gruvbox Dark",
        "GitHub Dark Default",
        "Rose Pine",
        "Atom One Dark",
        "Kanagawa Wave",
        "Everforest Dark Med",
    ]

    private static let featuredLightNames: [String] = [
        "Catppuccin Latte",
        "GitHub Light Default",
        "TokyoNight Day",
        "Atom One Light",
        "Rose Pine Dawn",
        "Gruvbox Light",
        "iTerm2 Solarized Light",
        "Everforest Light Med",
        "Nord Light",
        "Kanagawa Lotus",
    ]

    func systemAdaptivePair(availableThemes: Set<String>) -> (light: String, dark: String)? {
        Self.adaptivePairs.first { availableThemes.contains($0.light) && availableThemes.contains($0.dark) }
    }

    func systemAdaptiveExpression(availableThemes: Set<String>) -> String? {
        guard let pair = systemAdaptivePair(availableThemes: availableThemes) else { return nil }
        return "light:\(pair.light),dark:\(pair.dark)"
    }

    func curatedPresets(
        for filter: ThemeGalleryFilter,
        availableThemes: [String],
        defaultTitle: String,
        systemTitle: String
    ) -> [CuratedThemePreset] {
        let available = Set(availableThemes)
        let defaultPreset = CuratedThemePreset(
            id: "preset.default",
            value: "",
            title: defaultTitle,
            isAdaptive: false,
            lightThemeName: nil,
            darkThemeName: nil
        )
        let darkAvailable = Self.featuredDarkNames.filter { available.contains($0) }
        let lightAvailable = Self.featuredLightNames.filter { available.contains($0) }

        func singlePreset(_ name: String) -> CuratedThemePreset {
            CuratedThemePreset(
                id: "preset.\(name)",
                value: name,
                title: name,
                isAdaptive: false,
                lightThemeName: nil,
                darkThemeName: nil
            )
        }

        switch filter {
        case .all:
            var result: [CuratedThemePreset] = [defaultPreset]
            if let pair = systemAdaptivePair(availableThemes: available) {
                result.append(
                    CuratedThemePreset(
                        id: "preset.system",
                        value: "light:\(pair.light),dark:\(pair.dark)",
                        title: systemTitle,
                        isAdaptive: true,
                        lightThemeName: pair.light,
                        darkThemeName: pair.dark
                    )
                )
            }
            for name in darkAvailable.prefix(3) {
                result.append(singlePreset(name))
            }
            for name in lightAvailable.prefix(3) {
                result.append(singlePreset(name))
            }
            return Array(result.prefix(8))

        case .dark:
            var result: [CuratedThemePreset] = [defaultPreset]
            for name in darkAvailable.prefix(7) {
                result.append(singlePreset(name))
            }
            return result

        case .light:
            var result: [CuratedThemePreset] = []
            if let pair = systemAdaptivePair(availableThemes: available), lightAvailable.isEmpty {
                result.append(
                    CuratedThemePreset(
                        id: "preset.system",
                        value: "light:\(pair.light),dark:\(pair.dark)",
                        title: systemTitle,
                        isAdaptive: true,
                        lightThemeName: pair.light,
                        darkThemeName: pair.dark
                    )
                )
            }
            for name in lightAvailable.prefix(8) {
                result.append(singlePreset(name))
            }
            return result
        }
    }

    private func insertCache(key: String, palette: TerminalThemePalette) {
        if paletteCache[key] == nil {
            cacheOrder.append(key)
            if cacheOrder.count > maxCacheEntries {
                let evicted = cacheOrder.removeFirst()
                paletteCache.removeValue(forKey: evicted)
            }
        }
        paletteCache[key] = palette
    }
}

extension Color {
    init?(hexString: String) {
        let raw = hexString.hasPrefix("#") ? String(hexString.dropFirst()) : hexString
        guard raw.count == 6, let value = UInt64(raw, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}

extension View {
    /// Reliably claims keyboard focus on macOS when a search bar, popover, or
    /// window appears (or when `trigger` increments).
    func adeckHUDAutoFocusOnAppear(
        _ focus: FocusState<Bool>.Binding,
        enabled: Bool = true,
        trigger: Int = 0
    ) -> some View {
        modifier(AdeckHUDAutoFocusOnAppearModifier(focus: focus, focusOnAppear: enabled, trigger: trigger))
    }
}

private struct AdeckHUDAutoFocusOnAppearModifier: ViewModifier {
    let focus: FocusState<Bool>.Binding
    let focusOnAppear: Bool
    let trigger: Int

    @State private var isMounted = false
    @State private var focusTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onAppear {
                isMounted = true
                if focusOnAppear {
                    scheduleFocus()
                }
            }
            .onDisappear {
                isMounted = false
                focusTask?.cancel()
                focusTask = nil
            }
            .onChange(of: trigger) { _, _ in
                guard isMounted else { return }
                scheduleFocus()
            }
            .onChange(of: focusOnAppear) { _, shouldFocus in
                guard isMounted, shouldFocus else { return }
                scheduleFocus()
            }
    }

    private func scheduleFocus() {
        focusTask?.cancel()
        focusTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, isMounted else { return }
            focus.wrappedValue = true

            for delayNs in [60_000_000 as UInt64, 80_000_000 as UInt64] {
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, isMounted else { return }
                if focus.wrappedValue { return }
                focus.wrappedValue = true
            }
        }
    }
}

// MARK: - Effect Timing Badges & Shared Chrome

public enum SettingEffectTiming: String, CaseIterable, Sendable {
    case instant = "instant"
    case newWindow = "new_window"
    case restart = "restart"

    public var requiresRestart: Bool {
        self == .restart
    }

    var icon: String {
        switch self {
        case .instant: return "bolt.fill"
        case .newWindow: return "macwindow.badge.plus"
        case .restart: return "arrow.clockwise"
        }
    }

    var color: Color {
        switch self {
        case .instant: return .green
        case .newWindow: return AdeckHighlight.foreground
        case .restart: return .orange
        }
    }

    var l10nKey: String {
        switch self {
        case .instant: return "settings_effect_instant"
        case .newWindow: return "settings_effect_new_window"
        case .restart: return "settings_effect_restart"
        }
    }
}

struct SettingsEffectBadge: View {
    @ObservedObject private var l10n = L10n.shared
    let timing: SettingEffectTiming

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: timing.icon)
                .font(.system(size: 9, weight: .semibold))
            Text(l10n[timing.l10nKey])
                .font(.system(size: 10, weight: .medium))
        }
        .foregroundStyle(timing.color)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(
            Capsule(style: .continuous)
                .fill(timing.color.opacity(0.13))
        )
    }
}

struct SettingsPageHeaderBanner: View {
    let title: String
    let subtitle: String
    let icon: String
    let color: Color
    var badge: SettingEffectTiming? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(color.gradient)
                    .frame(width: 36, height: 36)
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: 16, weight: .semibold))
                    if let badge {
                        SettingsEffectBadge(timing: badge)
                    }
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Numeric Slider Row for Ghostty String-Backed Values

/// Clean numeric slider that maps empty Ghostty config values to a known
/// default while allowing one-click reset back to default.
struct SettingsNumericSliderRow: View {
    @ObservedObject private var l10n = L10n.shared
    let title: String
    let subtitle: String?
    @Binding var rawValue: String
    let defaultValue: Double
    let range: ClosedRange<Double>
    let step: Double
    let formatValue: (Double) -> String
    let serializeValue: (Double) -> String
    var timingBadge: SettingEffectTiming? = nil

    private var numericValue: Double {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let parsed = Double(trimmed) else {
            return defaultValue
        }
        return min(max(parsed, range.lowerBound), range.upperBound)
    }

    private var isCustomized: Bool {
        !rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(title)
                if let timingBadge {
                    SettingsEffectBadge(timing: timingBadge)
                }
                Spacer()
                if isCustomized {
                    Button(l10n["settings_reset_short"]) {
                        rawValue = ""
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                Text(formatValue(numericValue))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(isCustomized ? .primary : .secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.secondary.opacity(0.12))
                    )
            }

            Slider(
                value: Binding(
                    get: { numericValue },
                    set: { newValue in
                        if abs(newValue - defaultValue) < step * 0.25 {
                            rawValue = ""
                        } else {
                            rawValue = serializeValue(newValue)
                        }
                    }
                ),
                in: range,
                step: step
            )

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Clean native Toggle backed by a Ghostty tri-state config string
/// (`""` = default, `"true"`, `"false"`).
struct TerminalBoolToggleRow: View {
    let title: String
    let subtitle: String?
    @Binding var rawValue: String
    let defaultValue: Bool
    var timingBadge: SettingEffectTiming? = nil

    private var isOnBinding: Binding<Bool> {
        Binding(
            get: {
                switch rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "true": return true
                case "false": return false
                default: return defaultValue
                }
            },
            set: { newValue in
                rawValue = (newValue == defaultValue) ? "" : (newValue ? "true" : "false")
            }
        )
    }

    var body: some View {
        Toggle(isOn: isOnBinding) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                    if let timingBadge {
                        SettingsEffectBadge(timing: timingBadge)
                    }
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

// MARK: - Visual Option Card Grid

struct VisualOptionCard<Content: View>: View {
    let title: String
    let subtitle: String?
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let preview: () -> Content

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                preview()
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(
                                isSelected ? AdeckHighlight.accent : Color.secondary.opacity(0.22),
                                lineWidth: isSelected ? 2 : 1
                            )
                    )

                VStack(spacing: 1) {
                    Text(title)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? AdeckHighlight.accent.opacity(0.12) : Color.secondary.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isSelected ? AdeckHighlight.accent.opacity(0.55) : Color.clear,
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Live Terminal Appearance Preview

/// Interactive mini-terminal hero card showing real-time changes to theme,
/// font family/size/thicken, opacity/blur, cursor style/blink, and split dimming.
struct TerminalAppearanceHeroPreview: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var l10n = L10n.shared
    let values: TerminalSettingsValues
    let configPath: String

    private var isConditionalTheme: Bool {
        TerminalThemePalette.isConditionalExpression(values.theme)
    }

    private var palette: TerminalThemePalette {
        // Ghostty's default theme is dark unless a light theme (or light:...,dark:...
        // conditional expression) is chosen. Window chrome follows the resolved palette.
        if values.theme.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .defaultDark
        }
        return TerminalThemeCatalog.shared.palette(
            for: values.theme,
            configPath: configPath,
            preferDark: colorScheme == .dark
        )
    }

    private var chromeTitlebarBackground: Color {
        palette.background.opacity(min(opacity + 0.08, 1.0))
    }

    private var chromeTitlebarForeground: Color {
        palette.foreground.opacity(0.72)
    }

    private var displayToneLabel: String {
        if isConditionalTheme {
            return l10n["terminal_system"]
        }
        return palette.isLight ? l10n["terminal_light"] : l10n["terminal_dark"]
    }

    private var displayToneIcon: String {
        if isConditionalTheme {
            return "circle.lefthalf.filled"
        }
        return palette.isLight ? "sun.max.fill" : "moon.fill"
    }

    private var resolvedFontSize: CGFloat {
        let parsed = Double(values.fontSize.trimmingCharacters(in: .whitespaces)) ?? 13.0
        return CGFloat(min(max(parsed, 9.0), 22.0))
    }

    private var previewFont: Font {
        let previewSize = max(10, min(resolvedFontSize * 0.86, 17))
        let family = values.fontFamily.trimmingCharacters(in: .whitespaces)
        let weight: Font.Weight = (values.fontThicken == "true") ? .medium : .regular
        if !family.isEmpty {
            return .custom(family, size: previewSize).weight(weight)
        }
        return .system(size: previewSize, weight: weight, design: .monospaced)
    }

    private var opacity: Double {
        let parsed = Double(values.backgroundOpacity.trimmingCharacters(in: .whitespaces)) ?? 1.0
        return min(max(parsed, 0.25), 1.0)
    }

    private var unfocusedOpacity: Double {
        let parsed = Double(values.unfocusedSplitOpacity.trimmingCharacters(in: .whitespaces)) ?? 0.7
        return min(max(parsed, 0.2), 1.0)
    }

    private var resolvedCursorStyle: String {
        values.cursorStyle.isEmpty ? "block" : values.cursorStyle
    }

    private var cursorShouldBlink: Bool {
        values.cursorStyleBlink != "false"
    }

    private var hasBlur: Bool {
        let raw = values.backgroundBlur.trimmingCharacters(in: .whitespaces)
        return !raw.isEmpty && raw != "false"
    }

    private var displayThemeName: String {
        values.theme.isEmpty ? l10n["terminal_theme_default"] : values.theme
    }

    private var displayFontName: String {
        let name = values.fontFamily.isEmpty ? "JetBrains Mono" : values.fontFamily
        let pt = Int(resolvedFontSize.rounded())
        return "\(name) \(pt)pt"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                // Subtle wallpaper backdrop so opacity and blur immediately show through.
                LinearGradient(
                    colors: [
                        Color(red: 0.22, green: 0.36, blue: 0.78),
                        Color(red: 0.48, green: 0.24, blue: 0.68),
                        Color(red: 0.14, green: 0.56, blue: 0.62),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .overlay(
                    ZStack {
                        Circle()
                            .fill(Color.orange.opacity(0.45))
                            .frame(width: 90, height: 90)
                            .offset(x: -110, y: -30)
                        Circle()
                            .fill(Color.cyan.opacity(0.42))
                            .frame(width: 110, height: 110)
                            .offset(x: 120, y: 35)
                    }
                    .blur(radius: hasBlur ? 18 : 6)
                )

                // Mini macOS Terminal Window
                VStack(spacing: 0) {
                    // Window chrome / titlebar
                    HStack(spacing: 6) {
                        HStack(spacing: 5) {
                            Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34)).frame(width: 8, height: 8)
                            Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18)).frame(width: 8, height: 8)
                            Circle().fill(Color(red: 0.15, green: 0.79, blue: 0.25)).frame(width: 8, height: 8)
                        }
                        Spacer()
                        Text(verbatim: "adeck — ~/workspace")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(chromeTitlebarForeground)
                        Spacer()
                        HStack(spacing: 3) {
                            ForEach(Array(palette.swatchColors.enumerated()), id: \.offset) { _, swatch in
                                Circle().fill(swatch).frame(width: 5.5, height: 5.5)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(chromeTitlebarBackground)

                    Divider().opacity(0.25)

                    // Split Terminal Content (Active Left vs Unfocused Right)
                    HStack(spacing: 0) {
                        // Active split
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Text(verbatim: "➜")
                                    .foregroundStyle(palette.green)
                                Text(verbatim: "adeck")
                                    .foregroundStyle(palette.blue)
                                Text(verbatim: "git:(main)")
                                    .foregroundStyle(palette.purple)
                            }
                            HStack(spacing: 4) {
                                Text(verbatim: "claude")
                                    .foregroundStyle(palette.yellow)
                                Text(verbatim: "--status")
                                    .foregroundStyle(palette.foreground.opacity(0.85))
                            }
                            HStack(spacing: 4) {
                                Text(verbatim: "●")
                                    .foregroundStyle(palette.green)
                                Text(verbatim: "3 tests passed")
                                    .foregroundStyle(palette.cyan)
                            }
                            HStack(spacing: 0) {
                                Text(verbatim: "$ ")
                                    .foregroundStyle(palette.green)
                                Text(verbatim: "swift test ")
                                    .foregroundStyle(palette.foreground)
                                cursorGlyph
                            }
                        }
                        .font(previewFont)
                        .lineLimit(1)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Rectangle()
                            .fill(palette.foreground.opacity(0.14))
                            .frame(width: 1)

                        // Inactive split (demonstrates unfocused split opacity)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(l10n["settings_preview_inactive_split"])
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(palette.foreground.opacity(0.55))
                            Text(verbatim: "$ tail -f logs")
                                .foregroundStyle(palette.foreground.opacity(0.8))
                            Text(verbatim: "INFO ready 12ms")
                                .foregroundStyle(palette.green.opacity(0.9))
                            Text(verbatim: "SYNC connected")
                                .foregroundStyle(palette.blue.opacity(0.9))
                        }
                        .font(previewFont)
                        .lineLimit(1)
                        .padding(10)
                        .frame(width: 155, alignment: .leading)
                        .opacity(unfocusedOpacity)
                    }
                    .background(palette.background.opacity(opacity))
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            palette.isLight ? Color.black.opacity(0.14) : Color.white.opacity(0.18),
                            lineWidth: 1
                        )
                )
                .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
                .padding(12)
            }
            .frame(height: 152)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            // Compact live summary strip
            HStack(spacing: 10) {
                Label(displayThemeName, systemImage: "paintpalette.fill")
                Text(verbatim: "·")
                Label(displayToneLabel, systemImage: displayToneIcon)
                Text(verbatim: "·")
                Label(displayFontName, systemImage: "character.cursor.ibeam")
                Text(verbatim: "·")
                Label("\(Int((opacity * 100).rounded()))%", systemImage: "aqi.medium")
                Spacer()
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }

    @ViewBuilder
    private var cursorGlyph: some View {
        if cursorShouldBlink {
            TimelineView(.periodic(from: .now, by: 0.7)) { context in
                let visible = Int(context.date.timeIntervalSinceReferenceDate / 0.7) % 2 == 0
                CursorShapeView(style: resolvedCursorStyle, color: palette.cursor)
                    .opacity(visible ? 1.0 : 0.18)
            }
        } else {
            CursorShapeView(style: resolvedCursorStyle, color: palette.cursor)
        }
    }
}

struct CursorShapeView: View {
    let style: String
    let color: Color

    var body: some View {
        switch style {
        case "bar":
            Rectangle()
                .fill(color)
                .frame(width: 2, height: 13)
        case "underline":
            VStack {
                Spacer(minLength: 0)
                Rectangle()
                    .fill(color)
                    .frame(width: 8, height: 2)
            }
            .frame(width: 8, height: 13)
        case "block_hollow":
            Rectangle()
                .strokeBorder(color, lineWidth: 1.5)
                .frame(width: 8, height: 13)
        default:
            Rectangle()
                .fill(color)
                .frame(width: 8, height: 13)
        }
    }
}

// MARK: - Visual Card Pickers (Cursor / Theme Gallery / Titlebar / Blur)

struct CursorStyleCardPicker: View {
    @ObservedObject private var l10n = L10n.shared
    @Binding var selection: String

    private var resolved: String {
        selection.isEmpty ? "block" : selection
    }

    private var options: [(value: String, label: String)] {
        [
            ("block", l10n["terminal_cursor_block"]),
            ("bar", l10n["terminal_cursor_bar"]),
            ("underline", l10n["terminal_cursor_underline"]),
            ("block_hollow", l10n["terminal_cursor_hollow"]),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l10n["terminal_cursor_style"])
                .font(.body)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                ForEach(options, id: \.value) { option in
                    VisualOptionCard(
                        title: option.label,
                        subtitle: nil,
                        isSelected: resolved == option.value
                    ) {
                        selection = (option.value == "block") ? "" : option.value
                    } preview: {
                        ZStack {
                            Color(red: 0.11, green: 0.12, blue: 0.16)
                            HStack(spacing: 1) {
                                Text(verbatim: "$ ls ")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.85))
                                CursorShapeView(style: option.value, color: Color(red: 0.54, green: 0.71, blue: 0.98))
                            }
                        }
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct TerminalThemeGalleryPicker: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var l10n = L10n.shared
    let selection: String
    let configPath: String
    let onSelect: (String) -> Void

    @State private var filter: TerminalThemeCatalog.ThemeGalleryFilter = .all
    @State private var availableThemes: [String] = []
    @State private var isBrowserPresented = false
    @State private var search = ""
    @State private var customValue = ""
    @FocusState private var isSearchFocused: Bool

    private var availableSet: Set<String> {
        Set(availableThemes)
    }

    private var curatedPresets: [TerminalThemeCatalog.CuratedThemePreset] {
        TerminalThemeCatalog.shared.curatedPresets(
            for: filter,
            availableThemes: availableThemes,
            defaultTitle: l10n["terminal_theme_default"],
            systemTitle: l10n["terminal_system"]
        )
    }

    private var systemAdaptiveExpression: String? {
        TerminalThemeCatalog.shared.systemAdaptiveExpression(availableThemes: availableSet)
    }

    private var trimmedSelection: String {
        selection.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var selectionInCurrentGrid: Bool {
        curatedPresets.contains { $0.value == trimmedSelection }
    }

    private var activePalette: TerminalThemePalette {
        if trimmedSelection.isEmpty {
            return .defaultDark
        }
        return TerminalThemeCatalog.shared.palette(
            for: trimmedSelection,
            configPath: configPath,
            preferDark: colorScheme == .dark
        )
    }

    private var activeThemeLabel: String {
        if trimmedSelection.isEmpty {
            return l10n["terminal_theme_default"]
        }
        if let adaptive = systemAdaptiveExpression, trimmedSelection == adaptive {
            return l10n["terminal_system"]
        }
        return trimmedSelection
    }

    private var activeToneBadge: (label: String, icon: String) {
        if TerminalThemePalette.isConditionalExpression(trimmedSelection) {
            return (l10n["terminal_system"], "circle.lefthalf.filled")
        }
        return activePalette.isLight
            ? (l10n["terminal_light"], "sun.max.fill")
            : (l10n["terminal_dark"], "moon.fill")
    }

    private var filteredAllThemes: [String] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return availableThemes }
        return availableThemes.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header row: Theme title + active tone badge + All Themes browser button
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text(l10n["terminal_theme"])
                        .font(.body.weight(.medium))

                    HStack(spacing: 4) {
                        Image(systemName: activeToneBadge.icon)
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(activeToneBadge.label)
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.secondary.opacity(0.12))
                    )
                }

                Spacer(minLength: 8)

                Picker(l10n["terminal_theme"], selection: $filter) {
                    Text(l10n["settings_theme_filter_all"]).tag(TerminalThemeCatalog.ThemeGalleryFilter.all)
                    Text(l10n["terminal_dark"]).tag(TerminalThemeCatalog.ThemeGalleryFilter.dark)
                    Text(l10n["terminal_light"]).tag(TerminalThemeCatalog.ThemeGalleryFilter.light)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 156)

                Button {
                    refreshThemes()
                    customValue = selection
                    isBrowserPresented = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "paintpalette")
                            .font(.system(size: 11))
                        Text(allThemesButtonLabel)
                            .lineLimit(1)
                    }
                }
                .controlSize(.small)
                .popover(isPresented: $isBrowserPresented, arrowEdge: .trailing) {
                    allThemesBrowserPopover
                }
            }

            // If the active theme isn't in the visible curated grid (e.g. chosen from 400+ themes),
            // pin a compact active summary strip so the selection stays unmistakably visible.
            if !selectionInCurrentGrid {
                activeCustomThemeStrip
            }

            // Visual Theme Card Grid
            if curatedPresets.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "paintpalette")
                        .foregroundStyle(.secondary)
                    Text(l10n["settings_theme_no_presets_in_filter"])
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, 8)
            } else {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4),
                    spacing: 8
                ) {
                    ForEach(curatedPresets) { preset in
                        themeGalleryCard(preset: preset)
                    }
                }
            }

            Text(l10n["settings_theme_follows_window_desc"])
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
        .onAppear {
            refreshThemes()
        }
        .onChange(of: configPath) { _, _ in
            refreshThemes()
        }
    }

    private var allThemesButtonLabel: String {
        if availableThemes.isEmpty {
            return l10n["settings_theme_browse_all"]
        }
        return String(format: l10n["settings_theme_browse_all_count"], availableThemes.count)
    }

    private var activeCustomThemeStrip: some View {
        HStack(spacing: 10) {
            if TerminalThemePalette.isConditionalExpression(trimmedSelection) {
                let lightPalette = TerminalThemeCatalog.shared.palette(
                    for: trimmedSelection,
                    configPath: configPath,
                    preferDark: false
                )
                let darkPalette = TerminalThemeCatalog.shared.palette(
                    for: trimmedSelection,
                    configPath: configPath,
                    preferDark: true
                )
                splitThemeSwatchBadge(light: lightPalette, dark: darkPalette)
            } else {
                themeSwatchBadge(palette: activePalette)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(l10n["settings_theme_current"])
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(activeThemeLabel)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            if !trimmedSelection.isEmpty {
                Button(l10n["settings_reset_short"]) {
                    onSelect("")
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(AdeckHighlight.accent.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(AdeckHighlight.accent.opacity(0.45), lineWidth: 1)
        )
        .help(trimmedSelection)
        .contextMenu {
            themeContextMenu(themeValue: trimmedSelection, displayName: activeThemeLabel)
        }
    }

    @ViewBuilder
    private func themeGalleryCard(preset: TerminalThemeCatalog.CuratedThemePreset) -> some View {
        let isSelected = (trimmedSelection == preset.value)
        let resolvedSubtitle: String? = {
            if preset.isAdaptive {
                return l10n["settings_theme_tone_auto"]
            }
            let p = presetPalette(preset)
            return p.isLight ? l10n["terminal_light"] : l10n["terminal_dark"]
        }()

        Button {
            onSelect(preset.value)
        } label: {
            VStack(spacing: 6) {
                themeCardPreview(preset: preset)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(
                                isSelected ? AdeckHighlight.accent : Color.secondary.opacity(0.24),
                                lineWidth: isSelected ? 2 : 1
                            )
                    )
                    .overlay(alignment: .topTrailing) {
                        if isSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.white, AdeckHighlight.solidFill)
                                .padding(4)
                        }
                    }

                VStack(spacing: 1) {
                    Text(preset.title)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let resolvedSubtitle {
                        Text(resolvedSubtitle)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? AdeckHighlight.accent.opacity(0.12) : Color.secondary.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isSelected ? AdeckHighlight.accent.opacity(0.55) : Color.clear,
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .help(preset.value.isEmpty ? preset.title : preset.value)
        .contextMenu {
            themeContextMenu(themeValue: preset.value, displayName: preset.title)
        }
    }

    @ViewBuilder
    private func themeCardPreview(preset: TerminalThemeCatalog.CuratedThemePreset) -> some View {
        if preset.isAdaptive,
           let lightName = preset.lightThemeName,
           let darkName = preset.darkThemeName {
            let lightPalette = TerminalThemeCatalog.shared.palette(
                for: lightName,
                configPath: configPath,
                preferDark: false
            )
            let darkPalette = TerminalThemeCatalog.shared.palette(
                for: darkName,
                configPath: configPath,
                preferDark: true
            )
            HStack(spacing: 0) {
                miniTerminalCard(palette: lightPalette, showTrafficLights: true)
                miniTerminalCard(palette: darkPalette, showTrafficLights: false)
            }
        } else {
            miniTerminalCard(palette: presetPalette(preset), showTrafficLights: true)
        }
    }

    private func presetPalette(_ preset: TerminalThemeCatalog.CuratedThemePreset) -> TerminalThemePalette {
        if preset.value.isEmpty {
            return .defaultDark
        }
        return TerminalThemeCatalog.shared.palette(
            for: preset.value,
            configPath: configPath,
            preferDark: colorScheme == .dark
        )
    }

    private func miniTerminalCard(
        palette: TerminalThemePalette,
        showTrafficLights: Bool
    ) -> some View {
        VStack(spacing: 0) {
            // Mini titlebar matched to theme background
            HStack(spacing: 3) {
                if showTrafficLights {
                    Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34)).frame(width: 4.5, height: 4.5)
                    Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18)).frame(width: 4.5, height: 4.5)
                    Circle().fill(Color(red: 0.15, green: 0.79, blue: 0.25)).frame(width: 4.5, height: 4.5)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 5)
            .frame(height: 12)
            .background(palette.background)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(palette.foreground.opacity(palette.isLight ? 0.10 : 0.12))
                    .frame(height: 0.5)
            }

            // Mini terminal body with syntax-colored lines
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 1.5).fill(palette.green).frame(width: 8, height: 3)
                    RoundedRectangle(cornerRadius: 1.5).fill(palette.blue).frame(width: 18, height: 3)
                    RoundedRectangle(cornerRadius: 1.5).fill(palette.purple).frame(width: 12, height: 3)
                }
                HStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 1.5).fill(palette.yellow).frame(width: 14, height: 3)
                    RoundedRectangle(cornerRadius: 1.5).fill(palette.foreground.opacity(0.65)).frame(width: 20, height: 3)
                }
                HStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 1.5).fill(palette.cyan).frame(width: 22, height: 3)
                    RoundedRectangle(cornerRadius: 1.5).fill(palette.red.opacity(0.85)).frame(width: 10, height: 3)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .background(palette.background)
        }
    }

    private var allThemesBrowserPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 12))
                TextField(l10n["terminal_theme_search"], text: $search)
                    .textFieldStyle(.plain)
                    .focused($isSearchFocused)
                    .adeckHUDAutoFocusOnAppear($isSearchFocused)
                if !search.isEmpty {
                    Button {
                        search = ""
                        isSearchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.secondary.opacity(0.10))
            )

            List {
                if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button {
                        onSelect("")
                        isBrowserPresented = false
                    } label: {
                        themeRow(
                            l10n["terminal_theme_default"],
                            palette: .defaultDark,
                            toneText: l10n["terminal_dark"],
                            selected: trimmedSelection.isEmpty
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        themeContextMenu(themeValue: "", displayName: l10n["terminal_theme_default"])
                    }

                    if let adaptive = systemAdaptiveExpression,
                       let pair = TerminalThemeCatalog.shared.systemAdaptivePair(availableThemes: availableSet) {
                        let lightPalette = TerminalThemeCatalog.shared.palette(
                            for: pair.light,
                            configPath: configPath,
                            preferDark: false
                        )
                        let darkPalette = TerminalThemeCatalog.shared.palette(
                            for: pair.dark,
                            configPath: configPath,
                            preferDark: true
                        )
                        Button {
                            onSelect(adaptive)
                            isBrowserPresented = false
                        } label: {
                            HStack(spacing: 10) {
                                splitThemeSwatchBadge(light: lightPalette, dark: darkPalette)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(l10n["terminal_system"])
                                        .lineLimit(1)
                                    Text(verbatim: "\(pair.light) / \(pair.dark)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if trimmedSelection == adaptive {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.tint)
                                }
                            }
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            themeContextMenu(themeValue: adaptive, displayName: l10n["terminal_system"])
                        }
                    }
                }

                ForEach(filteredAllThemes, id: \.self) { theme in
                    let palette = TerminalThemeCatalog.shared.palette(
                        for: theme,
                        configPath: configPath,
                        preferDark: colorScheme == .dark
                    )
                    Button {
                        onSelect(theme)
                        isBrowserPresented = false
                    } label: {
                        themeRow(
                            theme,
                            palette: palette,
                            toneText: palette.isLight ? l10n["terminal_light"] : l10n["terminal_dark"],
                            selected: trimmedSelection == theme
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        themeContextMenu(themeValue: theme, displayName: theme)
                    }
                }
            }
            .listStyle(.inset)

            Divider()
            Text(l10n["terminal_theme_custom_desc"])
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                TextField(l10n["terminal_theme_custom"], text: $customValue)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        applyCustomTheme()
                    }
                Button(l10n["terminal_theme_use_custom"]) {
                    applyCustomTheme()
                }
            }
        }
        .padding(14)
        .frame(width: 440, height: 480)
        .onExitCommand {
            if !search.isEmpty {
                search = ""
            } else {
                isBrowserPresented = false
            }
        }
    }

    private func applyCustomTheme() {
        onSelect(customValue.trimmingCharacters(in: .whitespacesAndNewlines))
        isBrowserPresented = false
    }

    private func refreshThemes() {
        availableThemes = TerminalThemeCatalog.shared.discoverThemes(configPath: configPath)
    }

    @ViewBuilder
    private func themeContextMenu(themeValue: String, displayName: String) -> some View {
        Button(l10n["settings_apply_theme"]) {
            onSelect(themeValue)
        }

        let copyTarget = themeValue.isEmpty ? displayName : themeValue
        Button(l10n["settings_copy_theme_name"]) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(copyTarget, forType: .string)
        }

        let resolvedName = TerminalThemePalette.resolveThemeName(
            from: themeValue,
            preferDark: colorScheme == .dark
        )
        if let fileURL = TerminalThemeCatalog.shared.themeFileURL(
            for: resolvedName,
            configPath: configPath
        ) {
            Button(l10n["settings_reveal_theme_file"]) {
                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            }
        }

        if !themeValue.isEmpty {
            Divider()
            Button(l10n["settings_reset_default_theme"]) {
                onSelect("")
            }
        }
    }

    private func themeSwatchBadge(palette: TerminalThemePalette) -> some View {
        HStack(spacing: 2.5) {
            Circle().fill(palette.foreground).frame(width: 5, height: 5)
            Circle().fill(palette.green).frame(width: 5, height: 5)
            Circle().fill(palette.blue).frame(width: 5, height: 5)
            Circle().fill(palette.purple).frame(width: 5, height: 5)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(palette.background)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.28), lineWidth: 0.75)
        )
    }

    private func splitThemeSwatchBadge(
        light: TerminalThemePalette,
        dark: TerminalThemePalette
    ) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 2) {
                Circle().fill(light.blue).frame(width: 4.5, height: 4.5)
                Circle().fill(light.green).frame(width: 4.5, height: 4.5)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .background(light.background)

            HStack(spacing: 2) {
                Circle().fill(dark.blue).frame(width: 4.5, height: 4.5)
                Circle().fill(dark.purple).frame(width: 4.5, height: 4.5)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .background(dark.background)
        }
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.28), lineWidth: 0.75)
        )
    }

    private func themeRow(
        _ name: String,
        palette: TerminalThemePalette,
        toneText: String,
        selected: Bool
    ) -> some View {
        HStack(spacing: 10) {
            themeSwatchBadge(palette: palette)
            Text(name)
                .lineLimit(1)
            Spacer()
            Text(toneText)
                .font(.caption2)
                .foregroundStyle(.tertiary)
            if selected {
                Image(systemName: "checkmark")
                    .foregroundStyle(.tint)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

struct TitlebarStyleCardPicker: View {
    @ObservedObject private var l10n = L10n.shared
    @Binding var selection: String

    private var resolved: String {
        selection.isEmpty ? "transparent" : selection
    }

    private var options: [(value: String, label: String)] {
        [
            ("transparent", l10n["terminal_titlebar_transparent"]),
            ("native", l10n["terminal_titlebar_native"]),
            ("tabs", l10n["terminal_titlebar_tabs"]),
            ("hidden", l10n["terminal_titlebar_hidden"]),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                ForEach(options, id: \.value) { option in
                    VisualOptionCard(
                        title: option.label,
                        subtitle: nil,
                        isSelected: resolved == option.value
                    ) {
                        selection = (option.value == "transparent") ? "" : option.value
                    } preview: {
                        titlebarThumbnail(style: option.value)
                    }
                }
            }
            Text(l10n["settings_titlebar_new_window_hint"])
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func titlebarThumbnail(style: String) -> some View {
        let terminalBg = Color(red: 0.12, green: 0.14, blue: 0.19)
        VStack(spacing: 0) {
            if style != "hidden" {
                HStack(spacing: 3) {
                    Circle().fill(Color.red.opacity(0.85)).frame(width: 4.5, height: 4.5)
                    Circle().fill(Color.yellow.opacity(0.85)).frame(width: 4.5, height: 4.5)
                    Circle().fill(Color.green.opacity(0.85)).frame(width: 4.5, height: 4.5)
                    if style == "tabs" {
                        RoundedRectangle(cornerRadius: 2.5)
                            .fill(.white.opacity(0.22))
                            .frame(width: 24, height: 7)
                            .padding(.leading, 3)
                        RoundedRectangle(cornerRadius: 2.5)
                            .fill(.white.opacity(0.08))
                            .frame(width: 20, height: 7)
                    }
                    Spacer()
                }
                .padding(.horizontal, 6)
                .frame(height: 14)
                .background(style == "native" ? Color(white: 0.28) : terminalBg)
            }
            if style == "native" {
                Rectangle().fill(.white.opacity(0.12)).frame(height: 1)
            }
            VStack(alignment: .leading, spacing: 3) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color(red: 0.54, green: 0.71, blue: 0.98))
                    .frame(width: 30, height: 3)
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(.white.opacity(0.35))
                    .frame(width: 44, height: 3)
            }
            .padding(6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(terminalBg)
        }
    }
}

struct BackgroundBlurCardPicker: View {
    @ObservedObject private var l10n = L10n.shared
    @Binding var selection: String

    private var resolved: String {
        selection.isEmpty ? "false" : selection
    }

    private var options: [(value: String, label: String)] {
        [
            ("false", l10n["terminal_off"]),
            ("true", l10n["terminal_blur_standard"]),
            ("macos-glass-regular", l10n["terminal_blur_glass_regular_short"]),
            ("macos-glass-clear", l10n["terminal_blur_glass_clear_short"]),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(l10n["terminal_background_blur"])
                SettingsEffectBadge(timing: .restart)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                ForEach(options, id: \.value) { option in
                    VisualOptionCard(
                        title: option.label,
                        subtitle: nil,
                        isSelected: resolved == option.value
                    ) {
                        selection = (option.value == "false") ? "" : option.value
                    } preview: {
                        ZStack {
                            LinearGradient(
                                colors: [.blue.opacity(0.75), .purple.opacity(0.75), .teal.opacity(0.75)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                            switch option.value {
                            case "false":
                                Color(white: 0.12)
                            case "true":
                                Color(white: 0.14).opacity(0.72)
                                    .overlay(.ultraThinMaterial.opacity(0.65))
                            case "macos-glass-regular":
                                Color.white.opacity(0.14)
                                    .overlay(.regularMaterial.opacity(0.75))
                            default:
                                Color.white.opacity(0.08)
                                    .overlay(.ultraThinMaterial.opacity(0.5))
                            }
                            Text(verbatim: "Aa")
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Window Padding Live Diagram

struct WindowPaddingLiveDiagram: View {
    @ObservedObject private var l10n = L10n.shared
    let paddingXRaw: String
    let paddingYRaw: String
    let paddingColorRaw: String

    private var padX: CGFloat {
        let val = Double(paddingXRaw.trimmingCharacters(in: .whitespaces)) ?? 2.0
        return CGFloat(min(max(val, 0), 36))
    }

    private var padY: CGFloat {
        let val = Double(paddingYRaw.trimmingCharacters(in: .whitespaces)) ?? 2.0
        return CGFloat(min(max(val, 0), 36))
    }

    private var visualX: CGFloat { 4 + (padX / 36.0) * 26 }
    private var visualY: CGFloat { 4 + (padY / 36.0) * 18 }

    private var extendsColor: Bool {
        paddingColorRaw == "extend" || paddingColorRaw == "extend-always"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(extendsColor ? Color(red: 0.16, green: 0.24, blue: 0.34) : Color(red: 0.11, green: 0.12, blue: 0.16))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.white.opacity(0.15), lineWidth: 1)
                    )

                // Inner terminal content area inset by X and Y padding
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "$ adeck status")
                        .foregroundStyle(Color(red: 0.65, green: 0.89, blue: 0.63))
                    Text(verbatim: "● 2 active agents · 14ms render")
                        .foregroundStyle(.white.opacity(0.82))
                }
                .font(.system(size: 11, design: .monospaced))
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color(red: 0.16, green: 0.24, blue: 0.34).opacity(extendsColor ? 0.9 : 0.45))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(AdeckHighlight.accent.opacity(0.65), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                        )
                )
                .padding(.horizontal, visualX)
                .padding(.vertical, visualY)
            }
            .frame(height: 86)
            .animation(.easeOut(duration: 0.15), value: visualX)
            .animation(.easeOut(duration: 0.15), value: visualY)

            HStack {
                Text(String(format: l10n["settings_padding_preview_caption"], Int(padX.rounded()), Int(padY.rounded())))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }
}

// MARK: - Option-as-Alt Keycap Diagram

struct OptionAsAltVisualDiagram: View {
    @ObservedObject private var l10n = L10n.shared
    let selection: String

    private var leftActsAsAlt: Bool {
        selection.isEmpty || selection == "true" || selection == "left"
    }

    private var rightActsAsAlt: Bool {
        selection.isEmpty || selection == "true" || selection == "right"
    }

    var body: some View {
        HStack(spacing: 12) {
            keyResultTile(
                keycap: "Left ⌥ + F",
                result: leftActsAsAlt ? l10n["settings_opt_alt_word_jump"] : l10n["settings_opt_alt_special_char"],
                isAlt: leftActsAsAlt
            )
            keyResultTile(
                keycap: "Right ⌥ + F",
                result: rightActsAsAlt ? l10n["settings_opt_alt_word_jump"] : l10n["settings_opt_alt_special_char"],
                isAlt: rightActsAsAlt
            )
        }
        .padding(.vertical, 4)
    }

    private func keyResultTile(keycap: String, result: String, isAlt: Bool) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: keycap)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.secondary.opacity(0.14))
                )
            Image(systemName: "arrow.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
            Text(result)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isAlt ? AdeckHighlight.foreground : Color.orange)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.secondary.opacity(0.06))
        )
    }
}

// MARK: - Vivid Inline Effect Illustrations

struct AutosuggestionEffectPreview: View {
    @ObservedObject private var l10n = L10n.shared
    let enabled: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 0) {
                Text(verbatim: "$ ")
                    .foregroundStyle(.green)
                Text(verbatim: "git com")
                    .foregroundStyle(.white)
                if enabled {
                    Text(verbatim: "mit -m \"refactor\"")
                        .foregroundStyle(.white.opacity(0.38))
                }
            }
            .font(.system(size: 11.5, design: .monospaced))
            Spacer()
            Text(enabled ? l10n["settings_autosuggest_on_hint"] : l10n["settings_autosuggest_off_hint"])
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(enabled ? Color.cyan : Color.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(red: 0.11, green: 0.12, blue: 0.16))
        )
    }
}

struct SessionRestoreEffectPreview: View {
    @ObservedObject private var l10n = L10n.shared
    let enabled: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: enabled ? "clock.arrow.circlepath" : "sparkles")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(enabled ? Color.green : Color.secondary)
            if enabled {
                HStack(spacing: 5) {
                    tabChip("claude · api", active: true)
                    tabChip("zsh · ~/app", active: false)
                }
            } else {
                Text(l10n["settings_restore_off_preview"])
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(enabled ? l10n["settings_restore_on_badge"] : l10n["settings_restore_off_badge"])
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(enabled ? Color.green : Color.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.secondary.opacity(0.07))
        )
    }

    private func tabChip(_ title: String, active: Bool) -> some View {
        Text(verbatim: title)
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(active ? AdeckHighlight.accent.opacity(0.18) : Color.secondary.opacity(0.12))
            )
            .foregroundStyle(active ? AdeckHighlight.foreground : .secondary)
    }
}

struct KeepAwakeStatusCard: View {
    @ObservedObject private var l10n = L10n.shared
    let systemAwake: Bool
    let displayAwake: Bool
    var neverSleep: Bool = false

    var body: some View {
        HStack(spacing: 10) {
            statusPill(
                icon: systemAwake ? "bolt.shield.fill" : "moon.zzz.fill",
                color: systemAwake ? .green : .secondary,
                title: l10n["settings_keep_awake_mac_label"],
                state: systemAwake ? l10n["settings_keep_awake_state_awake"] : l10n["settings_keep_awake_state_sleep"]
            )
            statusPill(
                icon: (systemAwake && displayAwake) ? "sun.max.fill" : "display",
                color: (systemAwake && displayAwake) ? .orange : .secondary,
                title: l10n["settings_keep_awake_screen_label"],
                state: (systemAwake && displayAwake)
                    ? l10n["settings_keep_awake_screen_on"]
                    : l10n["settings_keep_awake_screen_dim"]
            )
            statusPill(
                icon: neverSleep ? "exclamationmark.triangle.fill" : "laptopcomputer",
                color: neverSleep ? .orange : .secondary,
                title: l10n["settings_keep_awake_lid_label"],
                state: neverSleep
                    ? l10n["settings_keep_awake_lid_awake"]
                    : l10n["settings_keep_awake_lid_normal"]
            )
        }
        .padding(.vertical, 2)
    }

    private func statusPill(icon: String, color: Color, title: String, state: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                Text(state)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(color.opacity(0.08))
        )
    }
}

struct MemoryReclamationGauge: View {
    @ObservedObject private var l10n = L10n.shared
    let thresholdMB: Int

    private var totalMemoryGB: Int {
        max(1, Int((Double(ProcessInfo.processInfo.physicalMemory) / (1024.0 * 1024.0 * 1024.0)).rounded()))
    }

    private var effectiveMB: Int? {
        if thresholdMB == MemoryReclamationSettings.disabledSentinelMB {
            return nil
        }
        if thresholdMB == MemoryReclamationSettings.autoSentinelMB {
            return MemoryReclamationSettings.recommendedThresholdMB()
        }
        return thresholdMB
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "memorychip")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(effectiveMB == nil ? Color.secondary : Color.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(String(format: l10n["settings_ram_detected"], totalMemoryGB))
                    .font(.system(size: 11, weight: .medium))
                if let effectiveMB {
                    Text(String(
                        format: l10n["settings_ram_reclaim_active"],
                        MemoryReclamationSettings.formatMB(effectiveMB)
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else {
                    Text(l10n["settings_ram_reclaim_disabled"])
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.secondary.opacity(0.06))
        )
    }
}

// MARK: - Settings Search Catalog

enum QuickPaletteSettingsTab: String, CaseIterable, Identifiable {
    case overview
    case clipboard
    case commands

    var id: String { rawValue }
}

struct SettingsSearchEntry: Identifiable, Hashable {
    let id: String
    let page: SettingsPage
    let qpTab: QuickPaletteSettingsTab?
    let titleKey: String
    let subtitleKey: String
    let keywords: [String]
}

enum SettingsSearchCatalog {
    static let allEntries: [SettingsSearchEntry] = [
        // Account & Login
        SettingsSearchEntry(
            id: "account.signIn",
            page: .account,
            qpTab: nil,
            titleKey: "account",
            subtitleKey: "account_subtitle",
            keywords: [
                "account", "login", "sign in", "google", "github", "oauth", "cloud",
                "vault", "remote", "logout", "server",
                "账号", "账户", "登录", "谷歌", "云端", "远程访问", "退出",
            ]
        ),
        SettingsSearchEntry(
            id: "account.sessions",
            page: .account,
            qpTab: nil,
            titleKey: "account_sessions_title",
            subtitleKey: "account_sessions_subtitle",
            keywords: [
                "session", "device", "devices", "revoke", "sign out", "linked",
                "会话", "设备", "在线设备", "下线", "注销", "关联",
            ]
        ),
        // General
        SettingsSearchEntry(
            id: "general.language",
            page: .general,
            qpTab: nil,
            titleKey: "language",
            subtitleKey: "language_restart_hint",
            keywords: ["language", "english", "chinese", "中文", "英文", "语言"]
        ),
        SettingsSearchEntry(
            id: "general.login",
            page: .general,
            qpTab: nil,
            titleKey: "launch_at_login",
            subtitleKey: "launch_at_login_enabled",
            keywords: ["login", "startup", "boot", "开机", "自启动"]
        ),
        SettingsSearchEntry(
            id: "general.onboardingBubbles",
            page: .general,
            qpTab: nil,
            titleKey: "onboarding_bubbles_enabled",
            subtitleKey: "onboarding_bubbles_enabled_desc",
            keywords: ["onboarding", "bubble", "tips", "guide", "hints", "引导", "气泡", "提示"]
        ),
        SettingsSearchEntry(
            id: "general.keepAwake",
            page: .general,
            qpTab: nil,
            titleKey: "keep_awake_enabled",
            subtitleKey: "keep_awake_enabled_desc",
            keywords: ["awake", "sleep", "caffeinate", "display", "防休眠", "常亮", "屏幕"]
        ),
        // Appearance
        SettingsSearchEntry(
            id: "appearance.theme",
            page: .terminalAppearance,
            qpTab: nil,
            titleKey: "terminal_theme",
            subtitleKey: "settings_search_theme_sub",
            keywords: ["theme", "color", "dark", "light", "palette", "主题", "配色", "深色", "浅色"]
        ),
        SettingsSearchEntry(
            id: "appearance.font",
            page: .terminalAppearance,
            qpTab: nil,
            titleKey: "terminal_fonts",
            subtitleKey: "settings_search_font_sub",
            keywords: ["font", "size", "thicken", "jetbrains", "字体", "字号", "加粗"]
        ),
        SettingsSearchEntry(
            id: "appearance.opacity",
            page: .terminalAppearance,
            qpTab: nil,
            titleKey: "terminal_background_opacity",
            subtitleKey: "terminal_restart_required",
            keywords: ["opacity", "blur", "glass", "transparent", "透明度", "模糊", "毛玻璃", "背景"]
        ),
        SettingsSearchEntry(
            id: "appearance.cursor",
            page: .terminalAppearance,
            qpTab: nil,
            titleKey: "terminal_cursor_splits",
            subtitleKey: "settings_search_cursor_sub",
            keywords: ["cursor", "blink", "split", "dim", "光标", "闪烁", "分屏"]
        ),
        // Experimental Features
        SettingsSearchEntry(
            id: "experimental.adeckDaemon",
            page: .experimental,
            qpTab: nil,
            titleKey: "experimental_bots_title",
            subtitleKey: "experimental_bots_desc",
            keywords: ["experimental", "beta", "preview", "adeck-daemon", "feishu", "wechat", "实验", "实验性", "飞书", "微信"]
        ),
        SettingsSearchEntry(
            id: "experimental.aiVault",
            page: .experimental,
            qpTab: nil,
            titleKey: "experimental_ai_vault_title",
            subtitleKey: "experimental_ai_vault_desc",
            keywords: ["experimental", "adeck cloud", "cloud", "vault", "memory", "sync", "asset", "实验", "云端", "资产库", "记忆", "云同步"]
        ),
        SettingsSearchEntry(
            id: "experimental.splitPaneVisualAgent",
            page: .experimental,
            qpTab: nil,
            titleKey: "experimental_split_pane_visual_agent_title",
            subtitleKey: "experimental_split_pane_visual_agent_desc",
            keywords: ["experimental", "split", "pane", "visual", "agent", "current session", "terminal", "实验", "分栏", "分屏", "视觉视图"]
        ),
        SettingsSearchEntry(
            id: "experimental.agentSideChat",
            page: .experimental,
            qpTab: nil,
            titleKey: "experimental_agent_side_chat_title",
            subtitleKey: "experimental_agent_side_chat_desc",
            keywords: ["experimental", "btw", "side", "side chat", "companion", "fork", "ask", "实验", "侧聊", "旁路", "额外对话"]
        ),
        // Agent Hooks
        SettingsSearchEntry(
            id: "agent.hooks",
            page: .terminalAgent,
            qpTab: nil,
            titleKey: "agent_hooks_settings_toggle_title",
            subtitleKey: "agent_hooks_settings_toggle_desc",
            keywords: ["agent", "hook", "hooks", "claude", "codex", "history", "status", "状态", "历史", "开启"]
        ),
        SettingsSearchEntry(
            id: "adeck_daemon.debugPanel",
            page: .adeckDaemon,
            qpTab: nil,
            titleKey: "settings_search_adeck_daemon_debug_title",
            subtitleKey: "settings_search_adeck_daemon_debug_sub",
            keywords: ["adeck-daemon", "debug", "subagent", "worker", "dispatch", "inspect", "trace", "调试", "面板", "子agent", "子 Agent"]
        ),
        // AdeckDaemon
        SettingsSearchEntry(
            id: "adeckDaemon.channels",
            page: .adeckDaemon,
            qpTab: nil,
            titleKey: "adeckDaemon",
            subtitleKey: "settings_search_bots_sub",
            keywords: ["adeck-daemon", "mobile", "iphone", "ios", "feishu", "lark", "wechat", "remote", "model", "渠道", "飞书", "微信", "手机", "远程控制"]
        ),
        SettingsSearchEntry(
            id: "adeckDaemon.schedules",
            page: .adeckDaemon,
            qpTab: nil,
            titleKey: "agent_scheduled_tasks_title",
            subtitleKey: "agent_scheduled_tasks_desc",
            keywords: ["schedule", "scheduled", "cron", "timer", "bot", "agent", "automation", "recurring", "reminder", "定时", "定时任务", "周期", "计划任务", "机器人"]
        ),
        // Agents & Automation
        SettingsSearchEntry(
            id: "agent.approvals",
            page: .terminalAgent,
            qpTab: nil,
            titleKey: "terminal_handle_approvals",
            subtitleKey: "terminal_handle_approvals_desc",
            keywords: ["approval", "permission", "agent", "claude", "codex", "审批", "授权", "确认"]
        ),
        SettingsSearchEntry(
            id: "agent.autoApprove",
            page: .terminalAgent,
            qpTab: nil,
            titleKey: "auto_approve_tools",
            subtitleKey: "auto_approve_tools_desc",
            keywords: ["auto approve", "tools", "read", "grep", "自动批准", "自动放行", "工具"]
        ),
        SettingsSearchEntry(
            id: "agent.webhook",
            page: .terminalAgent,
            qpTab: nil,
            titleKey: "webhook_title",
            subtitleKey: "webhook_desc",
            keywords: ["webhook", "hook", "cwd", "exclude", "事件", "推送", "回调"]
        ),
        // Window & Layout
        SettingsSearchEntry(
            id: "window.titlebar",
            page: .terminalWindowQuick,
            qpTab: nil,
            titleKey: "terminal_titlebar_style",
            subtitleKey: "terminal_new_window_required",
            keywords: ["titlebar", "tabs", "hidden", "native", "window", "标题栏", "窗口", "标签"]
        ),
        SettingsSearchEntry(
            id: "window.toolTabs",
            page: .terminalWindowQuick,
            qpTab: nil,
            titleKey: "settings_window_tool_tabs_title",
            subtitleKey: "settings_window_tool_tabs_desc",
            keywords: [
                "tabs", "tool", "file", "preview", "git", "diff", "log", "session", "split",
                "cmd+[", "cmd+]", "顶部", "标签页", "文件", "浏览", "会话", "分屏", "弹窗"
            ]
        ),
        SettingsSearchEntry(
            id: "window.tabCloseReturnOrder",
            page: .terminalWindowQuick,
            qpTab: nil,
            titleKey: "settings_window_tab_close_return_order_title",
            subtitleKey: "settings_window_tab_close_return_order_desc",
            keywords: [
                "tab", "close", "return", "order", "mru", "last visited", "recent", "natural", "adjacent",
                "关闭", "标签页", "切换", "返回", "顺序", "上次停留", "最近", "自然顺序"
            ]
        ),
        SettingsSearchEntry(
            id: "window.sidebarTreeGuideWidth",
            page: .terminalWindowQuick,
            qpTab: nil,
            titleKey: "settings_window_sidebar_tree_guide_width_title",
            subtitleKey: "settings_window_sidebar_tree_guide_width_desc",
            keywords: [
                "sidebar", "rail", "tree", "guide", "line", "width", "stroke", "project", "bot",
                "侧边栏", "左侧栏", "树形", "竖线", "导轨", "线宽", "宽度", "项目"
            ]
        ),
        SettingsSearchEntry(
            id: "window.padding",
            page: .terminalWindowQuick,
            qpTab: nil,
            titleKey: "settings_window_padding_group",
            subtitleKey: "terminal_new_window_required",
            keywords: ["padding", "margin", "mouse", "边距", "内边距", "鼠标"]
        ),
        // Keybindings
        SettingsSearchEntry(
            id: "keybindings.tabs",
            page: .terminalKeybindings,
            qpTab: nil,
            titleKey: "keybind_group_tabs",
            subtitleKey: "settings_keybindings_subtitle",
            keywords: ["keybind", "shortcut", "tab", "previous_tab", "next_tab", "new_tab", "close", "switch", "快捷键", "切换", "标签页", "窗口", "全屏"]
        ),
        SettingsSearchEntry(
            id: "keybindings.splits",
            page: .terminalKeybindings,
            qpTab: nil,
            titleKey: "keybind_group_splits",
            subtitleKey: "settings_keybindings_subtitle",
            keywords: ["keybind", "shortcut", "split", "new_split", "goto_split", "zoom", "equalize", "快捷键", "分屏", "聚焦", "放大"]
        ),
        SettingsSearchEntry(
            id: "keybindings.viewTools",
            page: .terminalKeybindings,
            qpTab: nil,
            titleKey: "terminalKeybindings",
            subtitleKey: "settings_keybindings_subtitle",
            keywords: ["keybind", "shortcut", "clear_screen", "font", "find", "quick_terminal", "command_palette", "prompt", "ghostty", "快捷键", "清屏", "字体", "快速终端", "命令面板"]
        ),
        // Input & Safety
        SettingsSearchEntry(
            id: "input.optionAlt",
            page: .terminalInputSafety,
            qpTab: nil,
            titleKey: "terminal_option_as_alt",
            subtitleKey: "terminal_option_as_alt_desc",
            keywords: ["option", "alt", "keyboard", "meta", "键盘", "快捷键"]
        ),
        SettingsSearchEntry(
            id: "input.autosuggestion",
            page: .terminalInputSafety,
            qpTab: nil,
            titleKey: "terminal_autosuggestion",
            subtitleKey: "terminal_autosuggestion_desc",
            keywords: ["autosuggestion", "ghost", "autocomplete", "history", "自动补全", "命令建议"]
        ),
        SettingsSearchEntry(
            id: "input.sessionRestore",
            page: .terminalInputSafety,
            qpTab: nil,
            titleKey: "terminal_session_restore",
            subtitleKey: "terminal_session_restore_desc",
            keywords: ["restore", "session", "relaunch", "resume", "会话恢复", "重启恢复"]
        ),
        SettingsSearchEntry(
            id: "input.clipboardSafety",
            page: .terminalInputSafety,
            qpTab: nil,
            titleKey: "terminal_clipboard_safety",
            subtitleKey: "settings_search_safety_sub",
            keywords: ["copy", "paste", "protection", "confirm", "close", "剪贴板", "粘贴保护", "关闭确认"]
        ),
        // File Preview
        SettingsSearchEntry(
            id: "filePreview.types",
            page: .terminalFilePreview,
            qpTab: nil,
            titleKey: "terminalFilePreview",
            subtitleKey: "file_preview_desc",
            keywords: ["preview", "markdown", "pdf", "html", "image", "svg", "code", "文件预览", "文档"]
        ),
        // QuickPalette
        SettingsSearchEntry(
            id: "qp.hotkey",
            page: .quickPalette,
            qpTab: .overview,
            titleKey: "qpShortcuts",
            subtitleKey: "qp_shortcuts_desc",
            keywords: ["quickpalette", "launcher", "hotkey", "shortcut", "hyper", "全局快捷键", "呼出"]
        ),
        SettingsSearchEntry(
            id: "qp.clipboard",
            page: .quickPalette,
            qpTab: .clipboard,
            titleKey: "qpClipboard",
            subtitleKey: "qp_clipboard_desc",
            keywords: ["clipboard", "history", "snippets", "剪贴板历史", "片段", "缩写"]
        ),
        SettingsSearchEntry(
            id: "qp.commands",
            page: .quickPalette,
            qpTab: .commands,
            titleKey: "qpCommands",
            subtitleKey: "qp_commands_desc",
            keywords: ["commands", "quicklinks", "backup", "export", "import", "自定义命令", "快捷链接", "备份"]
        ),
        // Remote SSH
        SettingsSearchEntry(
            id: "remote.ssh",
            page: .remoteHosts,
            qpTab: nil,
            titleKey: "remoteHosts",
            subtitleKey: "remote_ssh_config_note",
            keywords: ["ssh", "remote", "host", "server", "远程主机", "服务器"]
        ),
        // Performance
        SettingsSearchEntry(
            id: "performance.memory",
            page: .performance,
            qpTab: nil,
            titleKey: "performance_terminal_memory",
            subtitleKey: "memory_reclamation_threshold_desc",
            keywords: ["performance", "memory", "ram", "gpu", "cpu", "throttle", "性能", "内存", "回收", "降频"]
        ),
        SettingsSearchEntry(
            id: "performance.hibernation",
            page: .performance,
            qpTab: nil,
            titleKey: "performance_agent_hibernation",
            subtitleKey: "agent_hibernation_desc",
            keywords: ["hibernation", "idle", "sleep", "agent", "休眠", "空闲"]
        ),
        SettingsSearchEntry(
            id: "performance.disk_cleanup",
            page: .performance,
            qpTab: nil,
            titleKey: "performance_disk_cleanup",
            subtitleKey: "disk_cleanup_auto_desc",
            keywords: ["disk", "storage", "cleanup", "gc", "runtime", "cache", "logs", "磁盘", "存储", "空间", "清理", "回收", "日志"]
        ),
    ]

    static func search(_ query: String, l10n: L10n) -> [SettingsSearchEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let terms = trimmed.lowercased().split(separator: " ").map(String.init)
        let isCloudAvailable = CloudAccountExtensionRegistry.isCloudAccountAvailableSnapshot
        return allEntries.filter { entry in
            if entry.id == "experimental.aiVault" && !isCloudAvailable {
                return false
            }
            let title = l10n[entry.titleKey].lowercased()
            let subtitle = l10n[entry.subtitleKey].lowercased()
            let pageTitle = l10n[entry.page.rawValue].lowercased()
            let haystack = ([title, subtitle, pageTitle] + entry.keywords.map { $0.lowercased() }).joined(separator: " ")
            return terms.allSatisfy { haystack.contains($0) }
        }
    }
}

// MARK: - Sidebar Tree Guide Line Width Control

struct SidebarTreeGuideWidthRow: View {
    @ObservedObject private var l10n = L10n.shared
    @Environment(\.colorScheme) private var colorScheme
    @Binding var width: Double

    private var isCustomized: Bool {
        abs(width - SidebarAppearanceSettings.defaultTreeGuideWidth) > 0.01
    }

    private var formattedValue: String {
        if width <= 0.01 {
            return l10n["settings_window_sidebar_tree_guide_hidden"]
        }
        if width.rounded() == width {
            return "\(Int(width)) pt"
        }
        return String(format: "%.1f pt", width)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(l10n["settings_window_sidebar_tree_guide_width_title"])
                SettingsEffectBadge(timing: .instant)
                Spacer()
                if isCustomized {
                    Button(l10n["settings_reset_short"]) {
                        width = SidebarAppearanceSettings.defaultTreeGuideWidth
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
                Text(formattedValue)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(width > 0 ? AdeckHighlight.foreground : .secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(width > 0 ? AdeckHighlight.accent.opacity(0.12) : Color.primary.opacity(0.06))
                    )
            }

            HStack(spacing: 10) {
                Text("0")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()

                Slider(
                    value: $width,
                    in: SidebarAppearanceSettings.minTreeGuideWidth...SidebarAppearanceSettings.maxTreeGuideWidth,
                    step: SidebarAppearanceSettings.treeGuideWidthStep
                )
                .tint(AdeckHighlight.accent)

                Text("4 pt")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }

            // Live miniature preview of aligned colored guide lines for Bots and Projects.
            HStack(spacing: 16) {
                previewCluster(
                    icon: "sparkles",
                    title: "Assistant",
                    accent: colorScheme == .dark ? Color(red: 0.25, green: 0.78, blue: 0.45) : Color(red: 0.12, green: 0.56, blue: 0.28),
                    rows: ["Review PR diff", "Release checklist"]
                )
                previewCluster(
                    icon: "folder.fill",
                    title: "adeck",
                    accent: colorScheme == .dark ? Color(red: 0.84, green: 0.55, blue: 0.33) : Color(red: 0.68, green: 0.33, blue: 0.09),
                    rows: ["main · refactor rail", "cargo test"]
                )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.04 : 0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
            )

            Text(l10n["settings_window_sidebar_tree_guide_width_desc"])
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    private func previewCluster(
        icon: String,
        title: String,
        accent: Color,
        rows: [String]
    ) -> some View {
        let guideW = CGFloat(width)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 10)
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(accent)
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.9))
            }
            VStack(alignment: .leading, spacing: 2) {
                ForEach(rows, id: \.self) { row in
                    Text(row)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.leading, 14)
            .overlay(alignment: .leading) {
                if guideW > 0 {
                    Capsule(style: .continuous)
                        .fill(accent.opacity(colorScheme == .dark ? 0.65 : 0.58))
                        .frame(width: guideW)
                        .padding(.leading, max(0, 5 - guideW * 0.5))
                        .padding(.vertical, 1.5)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
