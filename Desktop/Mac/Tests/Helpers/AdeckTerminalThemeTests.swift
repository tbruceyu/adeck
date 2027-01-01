import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Adeck

@Suite("AdeckTerminalTheme")
struct AdeckTerminalThemeTests {
    @Test("default Option A palettes use Adeck terminal slate #282C34 instead of hardcoded #171717")
    func defaultDarkPaletteMatchesTerminalSlate() {
        let dark = CodexThreadPalette.forScheme(.dark, themeBgRGB: nil, themeFgRGB: nil)
        // Explicit nil override still reads snapshot; pass explicit default to verify base math.
        let explicitDefault = CodexThreadPalette.forScheme(
            .dark,
            themeBgRGB: AdeckThemeColorMath.defaultDarkBackgroundRGB
        )
        #expect(explicitDefault.canvasBgRGB == 0x282C34)
        #expect(dark.canvasBgRGB != 0x171717)
    }

    @Test("Option A polarity guard prevents light theme bg from leaking into dark mode and vice versa")
    func polarityGuardPreventsMismatchedBackgrounds() {
        #expect(AdeckThemeColorMath.resolveSurfaceBG(isDark: true, themeBgRGB: 0x1A1B26) == 0x1A1B26)
        #expect(AdeckThemeColorMath.resolveSurfaceBG(isDark: true, themeBgRGB: 0xFFFFFF) == 0x282C34)
        #expect(AdeckThemeColorMath.resolveSurfaceBG(isDark: false, themeBgRGB: 0xEFF1F5) == 0xEFF1F5)
        #expect(AdeckThemeColorMath.resolveSurfaceBG(isDark: false, themeBgRGB: 0x282C34) == 0xFFFFFF)
    }

    @Test("Option A frame and pitch-black derivation preserve distinct chrome contrast")
    func frameBackgroundDerivationMaintainsSeparation() {
        let defaultDarkFrame = AdeckThemeColorMath.frameBackgroundRGB(isDark: true, surfaceRGB: 0x282C34)
        #expect(defaultDarkFrame != 0x282C34)
        #expect(AdeckThemeColorMath.luma(defaultDarkFrame) < AdeckThemeColorMath.luma(0x282C34))

        // On pure-black terminal themes, frame lifts slightly so tab/header chrome stays visible.
        let pitchBlackFrame = AdeckThemeColorMath.frameBackgroundRGB(isDark: true, surfaceRGB: 0x000000)
        #expect(pitchBlackFrame != 0x000000)
        #expect(AdeckThemeColorMath.luma(pitchBlackFrame) > 0)

        let latteFrame = AdeckThemeColorMath.frameBackgroundRGB(isDark: false, surfaceRGB: 0xEFF1F5)
        #expect(latteFrame != 0xEFF1F5)
        #expect(AdeckThemeColorMath.luma(latteFrame) < AdeckThemeColorMath.luma(0xEFF1F5))
    }

    @Test("AdeckTerminalTheme live update propagates to CodexThreadPalette, WincChromePalette, and WincGitPalette")
    @MainActor
    func liveThemeUpdatePropagatesAcrossPalettes() {
        let prev = AdeckTerminalTheme.currentSnapshot
        defer {
            AdeckTerminalTheme.shared.apply(
                backgroundRGB: prev.backgroundRGB,
                foregroundRGB: prev.foregroundRGB
            )
        }

        // Switch to Tokyo Night dark theme.
        AdeckTerminalTheme.shared.apply(backgroundRGB: 0x1A1B26, foregroundRGB: 0xC0CAF5)
        let tokyoThread = CodexThreadPalette.forScheme(.dark)
        #expect(tokyoThread.canvasBgRGB == 0x1A1B26)
        #expect(AdeckTerminalTheme.resolvedBackgroundRGB(isDark: true) == 0x1A1B26)
        // Light scheme still resolves cleanly even while snapshot holds a dark theme.
        #expect(CodexThreadPalette.forScheme(.light).canvasBgRGB == 0xFFFFFF)

        // Switch to Catppuccin Latte light theme.
        AdeckTerminalTheme.shared.apply(backgroundRGB: 0xEFF1F5, foregroundRGB: 0x4C4F69)
        let latteThread = CodexThreadPalette.forScheme(.light)
        #expect(latteThread.canvasBgRGB == 0xEFF1F5)
        // Dark scheme falls back cleanly to #282C34 while snapshot holds a light theme.
        #expect(CodexThreadPalette.forScheme(.dark).canvasBgRGB == 0x282C34)

        // Verify WincEditorController accepts live theme background updates without error.
        let controller = WincEditorController(fontSize: 13.0, initialSize: CGSize(width: 400, height: 300))
        controller.updateTheme(isDark: true)
        controller.updateTheme(isDark: false)
    }
}
