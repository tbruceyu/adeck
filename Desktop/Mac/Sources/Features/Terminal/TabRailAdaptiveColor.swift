#if os(macOS)
import AppKit
import SwiftUI

/// Appearance-aware color calibration for the Left Sidebar (`VerticalTabRail`,
/// `VerticalTabRailAppKitView`, `TerminalTabColor`, and `AdeckDaemonRailSectionView`).
///
/// Project group colors are rendered as 11pt semibold folder headers, 9pt
/// monospaced Git branch pills, card outlines, and compact rail bars over both
/// Dark Mode and Light Mode sidebar materials. Fixed HSB pastels designed for
/// Dark Mode lose contrast in Light Mode (especially yellow, lime green, and
/// cyan). This helper calibrates each hue's WCAG relative luminance per
/// appearance once at construction time so draw passes remain O(1).
enum TabRailAdaptiveColor {
    /// Target maximum WCAG relative luminance for chromatic foregrounds on Light
    /// Mode sidebar materials (~`#E4E5E7`, L ≈ 0.783), guaranteeing ≥ 4.5:1
    /// contrast on the sidebar surface and ≥ 5.8:1 on white.
    static let lightTargetMaxLuminance: Double = 0.130

    /// Minimum WCAG relative luminance for chromatic foregrounds on Dark Mode
    /// sidebar materials (~`#24262A`, L ≈ 0.019), lifting deep blue/indigo hues
    /// while preserving the existing Dark Mode pastel look for brighter hues.
    static let darkTargetMinLuminance: Double = 0.240

    static func isDarkAppearance(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    // MARK: - WCAG sRGB Luminance & Contrast Math

    static func linearizeSRGBChannel(_ channel: Double) -> Double {
        let clamped = min(max(channel, 0.0), 1.0)
        if clamped <= 0.04045 {
            return clamped / 12.92
        }
        return pow((clamped + 0.055) / 1.055, 2.4)
    }

    static func relativeLuminance(r: Double, g: Double, b: Double) -> Double {
        0.2126 * linearizeSRGBChannel(r)
            + 0.7152 * linearizeSRGBChannel(g)
            + 0.0722 * linearizeSRGBChannel(b)
    }

    static func relativeLuminance(of color: NSColor, appearance: NSAppearance) -> Double {
        var resolvedRGB: (Double, Double, Double) = (0, 0, 0)
        appearance.performAsCurrentDrawingAppearance {
            if let srgb = color.usingColorSpace(.sRGB) {
                resolvedRGB = (
                    Double(srgb.redComponent),
                    Double(srgb.greenComponent),
                    Double(srgb.blueComponent)
                )
            }
        }
        return relativeLuminance(r: resolvedRGB.0, g: resolvedRGB.1, b: resolvedRGB.2)
    }

    static func contrastRatio(luminance1: Double, luminance2: Double) -> Double {
        let lighter = max(luminance1, luminance2)
        let darker = min(luminance1, luminance2)
        return (lighter + 0.05) / (darker + 0.05)
    }

    static func hsbToSRGB(hue: Double, saturation: Double, brightness: Double) -> (r: Double, g: Double, b: Double) {
        let h = ((hue.truncatingRemainder(dividingBy: 1.0)) + 1.0).truncatingRemainder(dividingBy: 1.0)
        let s = min(max(saturation, 0.0), 1.0)
        let v = min(max(brightness, 0.0), 1.0)
        let scaled = h * 6.0
        let sector = Int(floor(scaled)) % 6
        let f = scaled - floor(scaled)
        let p = v * (1.0 - s)
        let q = v * (1.0 - f * s)
        let t = v * (1.0 - (1.0 - f) * s)
        switch sector {
        case 0: return (v, t, p)
        case 1: return (q, v, p)
        case 2: return (p, v, t)
        case 3: return (p, q, v)
        case 4: return (t, p, v)
        default: return (v, p, q)
        }
    }

    static func srgbToHSB(r: Double, g: Double, b: Double) -> (h: Double, s: Double, b: Double) {
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC

        let hue: Double
        if delta < 1e-6 {
            hue = 0.0
        } else if maxC == r {
            let raw = (g - b) / delta
            hue = ((raw.truncatingRemainder(dividingBy: 6.0)) + 6.0).truncatingRemainder(dividingBy: 6.0) / 6.0
        } else if maxC == g {
            hue = ((b - r) / delta + 2.0) / 6.0
        } else {
            hue = ((r - g) / delta + 4.0) / 6.0
        }

        let saturation = maxC < 1e-6 ? 0.0 : delta / maxC
        return (hue, saturation, maxC)
    }

    // MARK: - Automatic Project Group Palette

    /// Returns a dynamic `NSColor` calibrated for both Dark Mode and Light Mode
    /// from a palette hue in `[0, 1)`.
    static func groupNSColor(hue: Double) -> NSColor {
        let darkRGB = resolvedDarkGroupRGB(hue: hue)
        let lightRGB = resolvedLightGroupRGB(hue: hue)
        let darkNS = NSColor(srgbRed: darkRGB.r, green: darkRGB.g, blue: darkRGB.b, alpha: 1.0)
        let lightNS = NSColor(srgbRed: lightRGB.r, green: lightRGB.g, blue: lightRGB.b, alpha: 1.0)
        return NSColor(name: nil) { appearance in
            isDarkAppearance(appearance) ? darkNS : lightNS
        }
    }

    /// Light Mode jewel-tone calibration: boosts saturation slightly for warm
    /// yellow/amber/green hues so lowered brightness stays vibrant instead of
    /// muddy, then binary-searches brightness to hit `lightTargetMaxLuminance`.
    static func resolvedLightGroupRGB(hue: Double) -> (r: Double, g: Double, b: Double) {
        let normalizedHue = ((hue.truncatingRemainder(dividingBy: 1.0)) + 1.0).truncatingRemainder(dividingBy: 1.0)
        let saturation: Double
        if normalizedHue >= 0.08 && normalizedHue <= 0.22 {
            saturation = 0.88
        } else if normalizedHue > 0.22 && normalizedHue <= 0.55 {
            saturation = 0.80
        } else {
            saturation = 0.74
        }

        var lo = 0.15
        var hi = 0.76
        for _ in 0..<24 {
            let mid = (lo + hi) * 0.5
            let rgb = hsbToSRGB(hue: normalizedHue, saturation: saturation, brightness: mid)
            if relativeLuminance(r: rgb.r, g: rgb.g, b: rgb.b) > lightTargetMaxLuminance {
                hi = mid
            } else {
                lo = mid
            }
        }
        return hsbToSRGB(hue: normalizedHue, saturation: saturation, brightness: lo)
    }

    /// Dark Mode calibration: preserves the canonical `(S: 0.58, B: 0.82)` pastel
    /// palette for most hues and gently lifts only low-luminance deep blue/violet
    /// hues so they remain crisp on dark sidebar surfaces.
    static func resolvedDarkGroupRGB(hue: Double) -> (r: Double, g: Double, b: Double) {
        let normalizedHue = ((hue.truncatingRemainder(dividingBy: 1.0)) + 1.0).truncatingRemainder(dividingBy: 1.0)
        let baseS = 0.58
        let baseB = 0.82
        let baseRGB = hsbToSRGB(hue: normalizedHue, saturation: baseS, brightness: baseB)
        if relativeLuminance(r: baseRGB.r, g: baseRGB.g, b: baseRGB.b) >= darkTargetMinLuminance {
            return baseRGB
        }

        var lo = 0.0
        var hi = 1.0
        for _ in 0..<20 {
            let mid = (lo + hi) * 0.5
            let s = baseS - 0.16 * mid
            let b = baseB + 0.12 * mid
            let rgb = hsbToSRGB(hue: normalizedHue, saturation: s, brightness: b)
            if relativeLuminance(r: rgb.r, g: rgb.g, b: rgb.b) < darkTargetMinLuminance {
                lo = mid
            } else {
                hi = mid
            }
        }
        return hsbToSRGB(
            hue: normalizedHue,
            saturation: baseS - 0.16 * hi,
            brightness: baseB + 0.12 * hi
        )
    }

    // MARK: - General Light-Mode Luminance Clamping

    /// Clamps an arbitrary sRGB color's relative luminance in Light Mode so bright
    /// colors (e.g. `NSColor.systemYellow`, `.systemGreen`, `.systemMint`, or
    /// bright Bot accents) remain crisp and legible as text, icons, and pills on
    /// light sidebar surfaces.
    static func clampedForLightMode(
        r: Double,
        g: Double,
        b: Double,
        maxLuminance: Double = lightTargetMaxLuminance
    ) -> (r: Double, g: Double, b: Double) {
        if relativeLuminance(r: r, g: g, b: b) <= maxLuminance {
            return (r, g, b)
        }
        let hsb = srgbToHSB(r: r, g: g, b: b)
        let adjustedSaturation = hsb.s > 0.12 ? min(1.0, max(hsb.s, 0.82)) : hsb.s
        var lo = 0.0
        var hi = hsb.b
        for _ in 0..<24 {
            let mid = (lo + hi) * 0.5
            let rgb = hsbToSRGB(hue: hsb.h, saturation: adjustedSaturation, brightness: mid)
            if relativeLuminance(r: rgb.r, g: rgb.g, b: rgb.b) > maxLuminance {
                hi = mid
            } else {
                lo = mid
            }
        }
        return hsbToSRGB(hue: hsb.h, saturation: adjustedSaturation, brightness: lo)
    }

    /// Wraps an existing `NSColor` so Dark Mode resolves it untouched while Light
    /// Mode clamps excessive luminance for legible foreground/card rendering.
    static func adaptiveForegroundNSColor(
        from base: NSColor,
        maxLightLuminance: Double = lightTargetMaxLuminance
    ) -> NSColor {
        NSColor(name: nil) { appearance in
            if isDarkAppearance(appearance) {
                return base
            }
            var resolved = base
            appearance.performAsCurrentDrawingAppearance {
                if let srgb = base.usingColorSpace(.sRGB) {
                    let clamped = clampedForLightMode(
                        r: Double(srgb.redComponent),
                        g: Double(srgb.greenComponent),
                        b: Double(srgb.blueComponent),
                        maxLuminance: maxLightLuminance
                    )
                    resolved = NSColor(
                        srgbRed: clamped.r,
                        green: clamped.g,
                        blue: clamped.b,
                        alpha: srgb.alphaComponent
                    )
                }
            }
            return resolved
        }
    }

    /// Wraps a fixed sRGB accent color so Dark Mode uses the original RGB and
    /// Light Mode clamps relative luminance for legible pills, icons, and labels.
    static func adaptiveAccentColor(
        red: Double,
        green: Double,
        blue: Double,
        maxLightLuminance: Double = lightTargetMaxLuminance
    ) -> Color {
        let darkNS = NSColor(srgbRed: red, green: green, blue: blue, alpha: 1.0)
        let clamped = clampedForLightMode(
            r: red,
            g: green,
            b: blue,
            maxLuminance: maxLightLuminance
        )
        let lightNS = NSColor(srgbRed: clamped.r, green: clamped.g, blue: clamped.b, alpha: 1.0)
        return Color(nsColor: NSColor(name: nil) { appearance in
            isDarkAppearance(appearance) ? darkNS : lightNS
        })
    }

    // MARK: - Group Card & Pill Surface Tokens

    static func cardTopFillAlpha(isDark: Bool) -> CGFloat {
        isDark ? 0.10 : 0.085
    }

    static func cardBottomFillAlpha(isDark: Bool) -> CGFloat {
        isDark ? 0.045 : 0.030
    }

    static func cardBorderAlpha(isDark: Bool) -> CGFloat {
        isDark ? 0.28 : 0.26
    }

    static func branchPillFillAlpha(isDark: Bool) -> CGFloat {
        isDark ? 0.16 : 0.12
    }

    /// Top gradient fill for a project/sub-project group card.
    static func cardTopFillNSColor(for base: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            let alpha = cardTopFillAlpha(isDark: isDarkAppearance(appearance))
            var resolved = base.withAlphaComponent(alpha)
            appearance.performAsCurrentDrawingAppearance {
                resolved = base.withAlphaComponent(alpha)
            }
            return resolved
        }
    }

    /// Bottom gradient fill for a project/sub-project group card.
    static let cardBottomFillNSColor = NSColor(name: nil) { appearance in
        let alpha = cardBottomFillAlpha(isDark: isDarkAppearance(appearance))
        return NSColor.labelColor.withAlphaComponent(alpha)
    }

    /// Border stroke for a project/sub-project group card.
    static func cardBorderNSColor(for base: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            let alpha = cardBorderAlpha(isDark: isDarkAppearance(appearance))
            var resolved = base.withAlphaComponent(alpha)
            appearance.performAsCurrentDrawingAppearance {
                resolved = base.withAlphaComponent(alpha)
            }
            return resolved
        }
    }

    /// Translucent capsule fill behind the Git branch name inside a group header.
    static func branchPillFillNSColor(for base: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            let alpha = branchPillFillAlpha(isDark: isDarkAppearance(appearance))
            var resolved = base.withAlphaComponent(alpha)
            appearance.performAsCurrentDrawingAppearance {
                resolved = base.withAlphaComponent(alpha)
            }
            return resolved
        }
    }

    /// Opacity for colored vertical tree guide lines beneath expanded Bots and
    /// Projects in the left sidebar. Brightens subtly when the group owns the
    /// active selection while staying refined at widths up to 4pt.
    static func treeGuideAlpha(isDark: Bool, isActive: Bool) -> CGFloat {
        if isDark {
            return isActive ? 0.85 : 0.56
        }
        return isActive ? 0.78 : 0.50
    }

    /// Appearance-aware colored vertical guide stroke for a project/sub-project
    /// or Bot cluster in the left sidebar.
    static func treeGuideNSColor(for base: NSColor, isActive: Bool) -> NSColor {
        NSColor(name: nil) { appearance in
            let alpha = treeGuideAlpha(isDark: isDarkAppearance(appearance), isActive: isActive)
            var resolved = base.withAlphaComponent(alpha)
            appearance.performAsCurrentDrawingAppearance {
                resolved = base.withAlphaComponent(alpha)
            }
            return resolved
        }
    }

    /// Calm neutral surface tint for Git branch badges inside borderless tree
    /// project headers, keeping branch metadata crisp without competing with
    /// active selection highlights.
    static let neutralBranchBadgeFillNSColor = NSColor(name: nil) { appearance in
        let alpha: CGFloat = isDarkAppearance(appearance) ? 0.065 : 0.055
        return NSColor.labelColor.withAlphaComponent(alpha)
    }

    static var neutralBranchBadgeFillColor: Color {
        Color(nsColor: neutralBranchBadgeFillNSColor)
    }

    // MARK: - Semantic Status Colors for Left Sidebar

    /// Urgent agent-attention red indicator color.
    static let attentionRedNSColor = NSColor(name: nil) { appearance in
        if isDarkAppearance(appearance) {
            return .systemRed
        }
        return NSColor(srgbRed: 0.76, green: 0.14, blue: 0.14, alpha: 1.0)
    }

    static var attentionRedColor: Color { Color(nsColor: attentionRedNSColor) }

    /// Bell notification indicator dot (bright yellow in Dark Mode, crisp warm
    /// amber in Light Mode so small 6–7pt dots stay legible on light materials).
    static let bellNSColor = NSColor(name: nil) { appearance in
        if isDarkAppearance(appearance) {
            return .systemYellow
        }
        return NSColor(srgbRed: 0.60, green: 0.40, blue: 0.0, alpha: 1.0)
    }

    static var bellColor: Color { Color(nsColor: bellNSColor) }

    /// Running / working green indicator & label color (rich forest emerald in
    /// Light Mode for WCAG AA legibility on light sidebar surfaces, standard
    /// `.systemGreen` in Dark Mode).
    static let runningGreenNSColor = NSColor(name: nil) { appearance in
        if isDarkAppearance(appearance) {
            return .systemGreen
        }
        return NSColor(srgbRed: 0.082, green: 0.478, blue: 0.204, alpha: 1.0)
    }

    static var runningGreenColor: Color { Color(nsColor: runningGreenNSColor) }

    /// Waiting / attention amber-orange indicator color.
    static let waitingOrangeNSColor = NSColor(name: nil) { appearance in
        if isDarkAppearance(appearance) {
            return .systemOrange
        }
        return NSColor(srgbRed: 0.68, green: 0.32, blue: 0.0, alpha: 1.0)
    }

    static var waitingOrangeColor: Color { Color(nsColor: waitingOrangeNSColor) }
}
#endif
