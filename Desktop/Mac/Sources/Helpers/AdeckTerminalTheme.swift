#if os(macOS)
import AppKit
import Foundation
import SwiftUI

/// Pure sRGB color derivation utilities shared across Adeck's Swift UI palettes
/// (`CodexThreadPalette`, `WincChromePalette`, `WincGitPalette`) and mirrored
/// identically in Rust (`Desktop/Vendor/winc-embed/src/palette.rs` and `conversation.rs`).
enum AdeckThemeColorMath {
    /// Canonical Adeck dark terminal theme background (`#282C34`).
    static let defaultDarkBackgroundRGB: UInt32 = 0x282C34
    /// Canonical Adeck light surface background (`#FFFFFF`).
    static let defaultLightBackgroundRGB: UInt32 = 0xFFFFFF
    /// Canonical Adeck dark terminal foreground fallback.
    static let defaultDarkForegroundRGB: UInt32 = 0xDCE2EC
    /// Canonical Adeck light foreground fallback.
    static let defaultLightForegroundRGB: UInt32 = 0x1F2328

    /// Linearly blends two 24-bit sRGB colors (`0xRRGGBB`) by factor `t` in `[0, 1]`.
    static func mixRGB(_ a: UInt32, _ b: UInt32, t: Double) -> UInt32 {
        let clamped = min(max(t, 0.0), 1.0)
        let ar = Double((a >> 16) & 0xFF)
        let ag = Double((a >> 8) & 0xFF)
        let ab = Double(a & 0xFF)
        let br = Double((b >> 16) & 0xFF)
        let bg = Double((b >> 8) & 0xFF)
        let bb = Double(b & 0xFF)
        let r = UInt32(min(max((ar * (1.0 - clamped) + br * clamped).rounded(), 0.0), 255.0))
        let g = UInt32(min(max((ag * (1.0 - clamped) + bg * clamped).rounded(), 0.0), 255.0))
        let bl = UInt32(min(max((ab * (1.0 - clamped) + bb * clamped).rounded(), 0.0), 255.0))
        return (r << 16) | (g << 8) | bl
    }

    /// Perceptual relative luminance in `[0, 1]`.
    static func luma(_ rgb: UInt32) -> Double {
        let r = Double((rgb >> 16) & 0xFF) / 255.0
        let g = Double((rgb >> 8) & 0xFF) / 255.0
        let b = Double(rgb & 0xFF) / 255.0
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    /// Returns `true` when `rgb` is perceptually light.
    static func isLight(_ rgb: UInt32) -> Bool {
        luma(rgb) >= 0.5
    }

    /// Resolves the Option A surface background matching `isDark`, honoring
    /// `themeBgRGB` only when its polarity agrees with `isDark`.
    static func resolveSurfaceBG(isDark: Bool, themeBgRGB: UInt32?) -> UInt32 {
        if let rgb = themeBgRGB, isLight(rgb) != isDark {
            return rgb
        }
        return isDark ? defaultDarkBackgroundRGB : defaultLightBackgroundRGB
    }

    /// Resolves the Option A frame/chrome background (tab bar & window frame)
    /// derived from the active surface background.
    static func frameBackgroundRGB(isDark: Bool, surfaceRGB: UInt32) -> UInt32 {
        if isDark {
            return luma(surfaceRGB) < 0.04
                ? mixRGB(surfaceRGB, 0xFFFFFF, t: 0.03)
                : mixRGB(surfaceRGB, 0x000000, t: 0.16)
        } else {
            return mixRGB(surfaceRGB, 0x000000, t: 0.06)
        }
    }

    static func color(rgb: UInt32) -> Color {
        Color(
            .sRGB,
            red: Double((rgb >> 16) & 0xFF) / 255.0,
            green: Double((rgb >> 8) & 0xFF) / 255.0,
            blue: Double(rgb & 0xFF) / 255.0,
            opacity: 1.0
        )
    }

    static func nsColor(rgb: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255.0,
            green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
            blue: CGFloat(rgb & 0xFF) / 255.0,
            alpha: 1.0
        )
    }
}

/// Process-wide single source of truth for the active Ghostty/Adeck terminal
/// theme colors (`background` and `foreground`), synchronized by `AppDelegate`
/// on launch and every config reload so center conversation views, creation
/// canvases, drawers, File Preview, Diff Review, and Winc editors all follow
/// the active terminal theme live.
@MainActor
final class AdeckTerminalTheme: ObservableObject {
    struct Snapshot: Equatable, Sendable {
        var backgroundRGB: UInt32?
        var foregroundRGB: UInt32?
    }

    static let shared = AdeckTerminalTheme()
    static let didChangeNotification = Notification.Name("dev.adeck.terminalThemeDidChange")

    private nonisolated static let snapshotLock = NSLock()
    private nonisolated(unsafe) static var _snapshot = Snapshot(backgroundRGB: nil, foregroundRGB: nil)

    @Published private(set) var backgroundRGB: UInt32?
    @Published private(set) var foregroundRGB: UInt32?
    @Published private(set) var revision: UInt64 = 0

    private init() {}

    nonisolated static var currentSnapshot: Snapshot {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _snapshot
    }

    func sync(config: Ghostty.Config) {
        apply(
            backgroundRGB: config.explicitBackgroundRGB,
            foregroundRGB: config.explicitForegroundRGB
        )
    }

    func apply(backgroundRGB nextBG: UInt32?, foregroundRGB nextFG: UInt32?) {
        guard backgroundRGB != nextBG || foregroundRGB != nextFG else { return }
        Self.snapshotLock.lock()
        Self._snapshot = Snapshot(backgroundRGB: nextBG, foregroundRGB: nextFG)
        Self.snapshotLock.unlock()

        backgroundRGB = nextBG
        foregroundRGB = nextFG
        revision &+= 1
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    nonisolated static func resolvedBackgroundRGB(
        isDark: Bool,
        overrideRGB: UInt32? = nil
    ) -> UInt32 {
        let candidate = overrideRGB ?? currentSnapshot.backgroundRGB
        return AdeckThemeColorMath.resolveSurfaceBG(isDark: isDark, themeBgRGB: candidate)
    }

    nonisolated static func resolvedForegroundRGB(
        isDark: Bool,
        overrideRGB: UInt32? = nil
    ) -> UInt32 {
        let candidate = overrideRGB ?? currentSnapshot.foregroundRGB
        if let rgb = candidate, AdeckThemeColorMath.isLight(rgb) == isDark {
            return rgb
        }
        return isDark
            ? AdeckThemeColorMath.defaultDarkForegroundRGB
            : AdeckThemeColorMath.defaultLightForegroundRGB
    }

    nonisolated static func frameBackgroundRGB(
        isDark: Bool,
        overrideRGB: UInt32? = nil
    ) -> UInt32 {
        let surface = resolvedBackgroundRGB(isDark: isDark, overrideRGB: overrideRGB)
        return AdeckThemeColorMath.frameBackgroundRGB(isDark: isDark, surfaceRGB: surface)
    }

    nonisolated static func nsBackgroundColor(
        isDark: Bool,
        overrideRGB: UInt32? = nil
    ) -> NSColor {
        AdeckThemeColorMath.nsColor(
            rgb: resolvedBackgroundRGB(isDark: isDark, overrideRGB: overrideRGB)
        )
    }

    nonisolated static func nsFrameBackgroundColor(
        isDark: Bool,
        overrideRGB: UInt32? = nil
    ) -> NSColor {
        AdeckThemeColorMath.nsColor(
            rgb: frameBackgroundRGB(isDark: isDark, overrideRGB: overrideRGB)
        )
    }
}

#endif
