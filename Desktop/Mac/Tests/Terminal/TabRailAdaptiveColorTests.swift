import AppKit
import SwiftUI
import Testing
@testable import Adeck

@Suite
struct TabRailAdaptiveColorTests {
    private static let lightSidebarLuminance = TabRailAdaptiveColor.relativeLuminance(
        r: Double(0xE4) / 255.0,
        g: Double(0xE5) / 255.0,
        b: Double(0xE7) / 255.0
    )

    private static let darkSidebarLuminance = TabRailAdaptiveColor.relativeLuminance(
        r: Double(0x24) / 255.0,
        g: Double(0x26) / 255.0,
        b: Double(0x2A) / 255.0
    )

    @Test
    func allAutoGroupPaletteHuesMeetLightAndDarkContrast() throws {
        let lightAppearance = try #require(NSAppearance(named: .aqua))
        let darkAppearance = try #require(NSAppearance(named: .darkAqua))

        #expect(VerticalTabRail.groupColorPalette.count == 48)

        for hue in VerticalTabRail.groupColorPalette {
            let color = TabRailAdaptiveColor.groupNSColor(hue: hue)

            let lightLum = TabRailAdaptiveColor.relativeLuminance(of: color, appearance: lightAppearance)
            let darkLum = TabRailAdaptiveColor.relativeLuminance(of: color, appearance: darkAppearance)

            let lightContrast = TabRailAdaptiveColor.contrastRatio(
                luminance1: Self.lightSidebarLuminance,
                luminance2: lightLum
            )
            let darkContrast = TabRailAdaptiveColor.contrastRatio(
                luminance1: Self.darkSidebarLuminance,
                luminance2: darkLum
            )

            #expect(lightLum <= TabRailAdaptiveColor.lightTargetMaxLuminance + 0.005)
            #expect(lightContrast >= 4.5, "Light contrast \(lightContrast) too low for hue \(hue)")
            #expect(darkContrast >= 4.0, "Dark contrast \(darkContrast) too low for hue \(hue)")
            #expect(darkLum > lightLum, "Dark luminance should exceed light luminance for hue \(hue)")
        }
    }

    @Test
    func groupNSColorAdaptsDynamicallyAcrossAppearances() throws {
        let lightAppearance = try #require(NSAppearance(named: .aqua))
        let darkAppearance = try #require(NSAppearance(named: .darkAqua))

        var usedSlots: Set<Int> = []
        let agenticColor = VerticalTabRail.groupNSColor(
            for: "/Users/test/Projects/agentic-tty",
            host: nil,
            usedSlots: &usedSlots
        )
        let reportsColor = VerticalTabRail.groupNSColor(
            for: "/Users/test/tmp/health-check/reports",
            host: nil,
            usedSlots: &usedSlots
        )

        for color in [agenticColor, reportsColor] {
            let lightLum = TabRailAdaptiveColor.relativeLuminance(of: color, appearance: lightAppearance)
            let darkLum = TabRailAdaptiveColor.relativeLuminance(of: color, appearance: darkAppearance)
            let lightContrast = TabRailAdaptiveColor.contrastRatio(
                luminance1: Self.lightSidebarLuminance,
                luminance2: lightLum
            )
            #expect(lightContrast >= 4.5)
            #expect(darkLum > lightLum)
        }
    }

    @Test
    func customTerminalTabColorsAdaptForLightModeContrast() throws {
        let lightAppearance = try #require(NSAppearance(named: .aqua))
        let darkAppearance = try #require(NSAppearance(named: .darkAqua))

        #expect(TerminalTabColor.none.adaptiveGroupColor == nil)

        for tabColor in TerminalTabColor.allCases where tabColor != .none {
            let adapted = try #require(tabColor.adaptiveGroupColor)
            let lightLum = TabRailAdaptiveColor.relativeLuminance(of: adapted, appearance: lightAppearance)
            let lightContrast = TabRailAdaptiveColor.contrastRatio(
                luminance1: Self.lightSidebarLuminance,
                luminance2: lightLum
            )
            #expect(lightContrast >= 4.5, "Light contrast \(lightContrast) too low for \(tabColor)")

            let darkLum = TabRailAdaptiveColor.relativeLuminance(of: adapted, appearance: darkAppearance)
            let darkContrast = TabRailAdaptiveColor.contrastRatio(
                luminance1: Self.darkSidebarLuminance,
                luminance2: darkLum
            )
            #expect(darkContrast >= 3.0, "Dark contrast \(darkContrast) too low for \(tabColor)")
        }
    }

    @Test
    func semanticRailStatusColorsAreLegibleInLightMode() throws {
        let lightAppearance = try #require(NSAppearance(named: .aqua))
        let darkAppearance = try #require(NSAppearance(named: .darkAqua))

        for statusColor in [
            TabRailAdaptiveColor.attentionRedNSColor,
            TabRailAdaptiveColor.bellNSColor,
            TabRailAdaptiveColor.runningGreenNSColor,
            TabRailAdaptiveColor.waitingOrangeNSColor,
        ] {
            let lightLum = TabRailAdaptiveColor.relativeLuminance(of: statusColor, appearance: lightAppearance)
            let darkLum = TabRailAdaptiveColor.relativeLuminance(of: statusColor, appearance: darkAppearance)
            let lightContrast = TabRailAdaptiveColor.contrastRatio(
                luminance1: Self.lightSidebarLuminance,
                luminance2: lightLum
            )
            #expect(lightContrast >= 3.8)
            #expect(darkLum > lightLum)
        }
    }
}
