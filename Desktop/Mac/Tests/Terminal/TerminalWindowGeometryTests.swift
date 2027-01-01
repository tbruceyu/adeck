import AppKit
import Testing
@testable import Adeck

@Suite
struct TerminalWindowGeometryTests {
    @Test
    func oversizedFrameFitsDisplayWithNegativeOrigin() {
        let visible = NSRect(x: -1920, y: 40, width: 1920, height: 1040)
        let frame = NSRect(x: -1500, y: -100, width: 2600, height: 1700)
        #expect(TerminalWindowGeometry.constrained(frame, to: visible) == visible)
    }

    @Test
    func rightAndTopOverflowAreCorrected() {
        let visible = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let frame = NSRect(x: 1800, y: 800, width: 800, height: 500)
        #expect(TerminalWindowGeometry.constrained(frame, to: visible)
            == NSRect(x: 1120, y: 580, width: 800, height: 500))
    }

    @Test
    func leftAndBottomOverflowAreCorrected() {
        let visible = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let frame = NSRect(x: -100, y: -200, width: 800, height: 500)
        #expect(TerminalWindowGeometry.constrained(frame, to: visible)
            == NSRect(x: 0, y: 0, width: 800, height: 500))
    }

    @Test
    func manualFrameAlreadyOnScreenIsUnchanged() {
        let visible = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let frame = NSRect(x: 40, y: 80, width: 800, height: 500)
        #expect(TerminalWindowGeometry.constrained(frame, to: visible) == frame)
        #expect(!TerminalWindowGeometry.isMaximized(frame, on: visible))
    }

    @Test
    func frameOverlapChoosesDestinationDisplayNotPrimary() {
        let screens = [
            NSRect(x: 0, y: 0, width: 1512, height: 982),
            NSRect(x: -1920, y: 40, width: 1920, height: 1040),
        ]
        let frame = NSRect(x: -1800, y: 100, width: 900, height: 600)
        #expect(TerminalWindowGeometry.screenIndex(for: frame, visibleFrames: screens) == 1)
        #expect(TerminalWindowGeometry.screenIndex(
            for: NSRect(x: 4000, y: 4000, width: 100, height: 100), visibleFrames: screens) == nil)
    }

    @Test
    func maximizedDetectionAllowsPointRoundingWithoutTreatingManualSizesAsMaximized() {
        let visible = NSRect(x: -1920, y: 40, width: 1920, height: 1040)
        #expect(TerminalWindowGeometry.isMaximized(visible, on: visible))
        #expect(TerminalWindowGeometry.isMaximized(visible.insetBy(dx: 1, dy: 1), on: visible))
        #expect(!TerminalWindowGeometry.isMaximized(visible.insetBy(dx: 100, dy: 100), on: visible))
    }

    @Test
    func managedResizeStaysWithinCapturedSmallerDisplay() {
        let visible = NSRect(x: 1920, y: 40, width: 1280, height: 984)
        let requested = NSRect(x: 1920, y: 40, width: 3200, height: 1440)
        #expect(TerminalWindowGeometry.constrained(requested, to: visible) == visible)
    }
}
