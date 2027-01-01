#if os(macOS)
import AppKit
import SwiftUI

/// Canonical Adeck brand highlight color palette (Single Source of Truth).
///
/// Anchored to the crisp sky-cyan highlight established by the Right Sidebar
/// (`#47B8DB` / `#7AE0F5` in Dark Mode; `#2485A8` / `#1B7B9E` in Light Mode)
/// so every window, sidebar, panel, popover, pill, badge, focus ring, and
/// selection state shares one coherent highlight identity instead of falling
/// back to dark/saturated system blue (`#007AFF` / `Color.blue`) or ad-hoc
/// `.indigo` / `.teal` overrides.
public enum AdeckHighlight {
    // MARK: - Canonical sRGB Component Constants

    public static let darkAccentRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.28, 0.72, 0.86)
    public static let darkForegroundRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.48, 0.88, 0.96)
    public static let darkSolidFillRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.16, 0.56, 0.70)

    public static let lightAccentRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.14, 0.52, 0.66)
    public static let lightForegroundRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.106, 0.482, 0.620)
    public static let lightSolidFillRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.106, 0.482, 0.620)

    // MARK: - Fixed Dark / Light NSColor Primitives

    public static let nsDarkAccent = NSColor(
        srgbRed: darkAccentRGB.r,
        green: darkAccentRGB.g,
        blue: darkAccentRGB.b,
        alpha: 1.0
    )

    public static let nsDarkForeground = NSColor(
        srgbRed: darkForegroundRGB.r,
        green: darkForegroundRGB.g,
        blue: darkForegroundRGB.b,
        alpha: 1.0
    )

    public static let nsDarkSolidFill = NSColor(
        srgbRed: darkSolidFillRGB.r,
        green: darkSolidFillRGB.g,
        blue: darkSolidFillRGB.b,
        alpha: 1.0
    )

    public static let nsLightAccent = NSColor(
        srgbRed: lightAccentRGB.r,
        green: lightAccentRGB.g,
        blue: lightAccentRGB.b,
        alpha: 1.0
    )

    public static let nsLightForeground = NSColor(
        srgbRed: lightForegroundRGB.r,
        green: lightForegroundRGB.g,
        blue: lightForegroundRGB.b,
        alpha: 1.0
    )

    public static let nsLightSolidFill = NSColor(
        srgbRed: lightSolidFillRGB.r,
        green: lightSolidFillRGB.g,
        blue: lightSolidFillRGB.b,
        alpha: 1.0
    )

    // MARK: - Appearance Resolution

    private static func isDarkAppearance(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    public static func nsAccent(isDark: Bool) -> NSColor {
        isDark ? nsDarkAccent : nsLightAccent
    }

    public static func nsForeground(isDark: Bool) -> NSColor {
        isDark ? nsDarkForeground : nsLightForeground
    }

    public static func nsSolidFill(isDark: Bool) -> NSColor {
        isDark ? nsDarkSolidFill : nsLightSolidFill
    }

    // MARK: - Dynamic Appearance-Aware NSColors

    /// Primary brand highlight color for tinted fills, strokes, dividers, focus
    /// rings, indicators, and `.tint(...)`.
    public static let nsAccent = NSColor(name: nil) { appearance in
        isDarkAppearance(appearance) ? nsDarkAccent : nsLightAccent
    }

    /// High-legibility foreground highlight color for active text, SF Symbols,
    /// branch badges, links, and checkmarks.
    ///
    /// Uses luminous `#7AE0F5` on dark surfaces (matching the Right Sidebar
    /// active tab pill) and WCAG AA `#1B7B9E` on light surfaces.
    public static let nsForeground = NSColor(name: nil) { appearance in
        isDarkAppearance(appearance) ? nsDarkForeground : nsLightForeground
    }

    /// Solid highlight fill tuned for white foreground text/icons inside filled
    /// badges, pills, or prominent controls.
    public static let nsSolidFill = NSColor(name: nil) { appearance in
        isDarkAppearance(appearance) ? nsDarkSolidFill : nsLightSolidFill
    }

    /// Standard translucent fill for selected chips, pills, cards, and rows.
    public static let nsSoftFill = NSColor(name: nil) { appearance in
        if isDarkAppearance(appearance) {
            return nsDarkAccent.withAlphaComponent(0.15)
        }
        return nsLightAccent.withAlphaComponent(0.11)
    }

    /// Standard translucent stroke for selected chips, pills, cards, and focus borders.
    public static let nsSoftBorder = NSColor(name: nil) { appearance in
        if isDarkAppearance(appearance) {
            return nsDarkAccent.withAlphaComponent(0.36)
        }
        return nsLightAccent.withAlphaComponent(0.34)
    }

    /// High-contrast ink placed directly on top of a bright solid `accent` surface.
    public static let nsOnBrightFill = NSColor(name: nil) { appearance in
        if isDarkAppearance(appearance) {
            return NSColor(srgbRed: 0.024, green: 0.094, blue: 0.125, alpha: 1.0)
        }
        return .white
    }

    // MARK: - Dynamic SwiftUI Colors

    /// Primary brand highlight (`#47B8DB` dark / `#2485A8` light).
    public static var accent: Color { Color(nsColor: nsAccent) }

    /// Crisp active foreground text & icon highlight (`#7AE0F5` dark / `#1B7B9E` light).
    public static var foreground: Color { Color(nsColor: nsForeground) }

    /// Alias matching `TerminalChromeStyle.accentBright` (`#7AE0F5` dark / `#1B7B9E` light).
    public static var accentBright: Color { foreground }

    /// Solid highlight fill for badges, capsules, and primary controls with white text.
    public static var solidFill: Color { Color(nsColor: nsSolidFill) }

    /// Translucent selected-state surface fill.
    public static var softFill: Color { Color(nsColor: nsSoftFill) }

    /// Translucent selected-state border stroke.
    public static var softBorder: Color { Color(nsColor: nsSoftBorder) }

    /// High-contrast text/icon ink rendered on top of a solid `accent` background.
    public static var onBrightFill: Color { Color(nsColor: nsOnBrightFill) }

    // MARK: - Fixed Dark / Light SwiftUI Primitives (for dark-only HUD surfaces)

    public static let darkAccent = Color(
        red: Double(darkAccentRGB.r),
        green: Double(darkAccentRGB.g),
        blue: Double(darkAccentRGB.b)
    )

    public static let darkForeground = Color(
        red: Double(darkForegroundRGB.r),
        green: Double(darkForegroundRGB.g),
        blue: Double(darkForegroundRGB.b)
    )

    public static let darkSolidFill = Color(
        red: Double(darkSolidFillRGB.r),
        green: Double(darkSolidFillRGB.g),
        blue: Double(darkSolidFillRGB.b)
    )

    public static let lightAccent = Color(
        red: Double(lightAccentRGB.r),
        green: Double(lightAccentRGB.g),
        blue: Double(lightAccentRGB.b)
    )

    public static let lightForeground = Color(
        red: Double(lightForegroundRGB.r),
        green: Double(lightForegroundRGB.g),
        blue: Double(lightForegroundRGB.b)
    )

    public static let lightSolidFill = Color(
        red: Double(lightSolidFillRGB.r),
        green: Double(lightSolidFillRGB.g),
        blue: Double(lightSolidFillRGB.b)
    )

    // MARK: - Explicit ColorScheme Helpers

    public static func accent(for scheme: ColorScheme) -> Color {
        scheme == .dark ? darkAccent : lightAccent
    }

    public static func foreground(for scheme: ColorScheme) -> Color {
        scheme == .dark ? darkForeground : lightForeground
    }

    public static func solidFill(for scheme: ColorScheme) -> Color {
        scheme == .dark ? darkSolidFill : lightSolidFill
    }

    public static func softFill(for scheme: ColorScheme, prominent: Bool = false) -> Color {
        if scheme == .dark {
            return darkAccent.opacity(prominent ? 0.18 : 0.14)
        }
        return lightAccent.opacity(prominent ? 0.14 : 0.10)
    }

    public static func softBorder(for scheme: ColorScheme, prominent: Bool = false) -> Color {
        if scheme == .dark {
            return darkAccent.opacity(prominent ? 0.50 : 0.30)
        }
        return lightAccent.opacity(prominent ? 0.48 : 0.30)
    }

    public static func onBrightFill(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.024, green: 0.094, blue: 0.125)
            : .white
    }
}
#endif
