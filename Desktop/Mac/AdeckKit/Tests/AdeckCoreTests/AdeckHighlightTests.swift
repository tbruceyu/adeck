#if os(macOS)
import AppKit
import XCTest
@testable import AdeckHUD

final class AdeckHighlightTests: XCTestCase {
    private func relativeLuminance(r: CGFloat, g: CGFloat, b: CGFloat) -> CGFloat {
        func linearize(_ c: CGFloat) -> CGFloat {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
    }

    private func contrastRatio(
        _ lhs: (CGFloat, CGFloat, CGFloat),
        _ rhs: (CGFloat, CGFloat, CGFloat)
    ) -> CGFloat {
        let l1 = relativeLuminance(r: lhs.0, g: lhs.1, b: lhs.2)
        let l2 = relativeLuminance(r: rhs.0, g: rhs.1, b: rhs.2)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private func resolvedRGB(_ color: NSColor, appearanceName: NSAppearance.Name) -> (CGFloat, CGFloat, CGFloat) {
        var result: (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        guard let appearance = NSAppearance(named: appearanceName) else {
            XCTFail("Missing NSAppearance \(appearanceName.rawValue)")
            return result
        }
        appearance.performAsCurrentDrawingAppearance {
            guard let srgb = color.usingColorSpace(.sRGB) else {
                XCTFail("Failed to convert color to sRGB")
                return
            }
            result = (srgb.redComponent, srgb.greenComponent, srgb.blueComponent)
        }
        return result
    }

    func testDynamicAccentMatchesCanonicalRightSidebarCyanInDarkAndLight() {
        let darkAccent = resolvedRGB(AdeckHighlight.nsAccent, appearanceName: .darkAqua)
        XCTAssertEqual(darkAccent.0, 0.28, accuracy: 0.005)
        XCTAssertEqual(darkAccent.1, 0.72, accuracy: 0.005)
        XCTAssertEqual(darkAccent.2, 0.86, accuracy: 0.005)

        let darkFg = resolvedRGB(AdeckHighlight.nsForeground, appearanceName: .darkAqua)
        XCTAssertEqual(darkFg.0, 0.48, accuracy: 0.005)
        XCTAssertEqual(darkFg.1, 0.88, accuracy: 0.005)
        XCTAssertEqual(darkFg.2, 0.96, accuracy: 0.005)

        let lightAccent = resolvedRGB(AdeckHighlight.nsAccent, appearanceName: .aqua)
        XCTAssertEqual(lightAccent.0, 0.14, accuracy: 0.005)
        XCTAssertEqual(lightAccent.1, 0.52, accuracy: 0.005)
        XCTAssertEqual(lightAccent.2, 0.66, accuracy: 0.005)

        let lightFg = resolvedRGB(AdeckHighlight.nsForeground, appearanceName: .aqua)
        XCTAssertEqual(lightFg.0, 0.106, accuracy: 0.005)
        XCTAssertEqual(lightFg.1, 0.482, accuracy: 0.005)
        XCTAssertEqual(lightFg.2, 0.620, accuracy: 0.005)
    }

    func testHighlightForegroundMeetsWCAGContrastInBothThemes() {
        let darkCanvas: (CGFloat, CGFloat, CGFloat) = (0x17 / 255.0, 0x17 / 255.0, 0x17 / 255.0)
        let lightCanvas: (CGFloat, CGFloat, CGFloat) = (1.0, 1.0, 1.0)

        let darkFg = resolvedRGB(AdeckHighlight.nsForeground, appearanceName: .darkAqua)
        let darkAccent = resolvedRGB(AdeckHighlight.nsAccent, appearanceName: .darkAqua)
        let lightFg = resolvedRGB(AdeckHighlight.nsForeground, appearanceName: .aqua)
        let lightSolid = resolvedRGB(AdeckHighlight.nsSolidFill, appearanceName: .aqua)

        XCTAssertGreaterThan(contrastRatio(darkFg, darkCanvas), 10.0)
        XCTAssertGreaterThan(contrastRatio(darkAccent, darkCanvas), 7.0)
        XCTAssertGreaterThanOrEqual(contrastRatio(lightFg, lightCanvas), 4.5)
        XCTAssertGreaterThanOrEqual(contrastRatio(lightSolid, lightCanvas), 4.5)
    }
}
#endif
