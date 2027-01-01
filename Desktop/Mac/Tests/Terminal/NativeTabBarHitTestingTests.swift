import AppKit
import Testing
@testable import Adeck

@Suite
@MainActor
struct NativeTabBarHitTestingTests {
    @Test
    func visibleTabsUseTheirHostWindowsCoordinates() {
        let (window, tabBar, buttons) = makeTabBar()
        defer { window.close() }
        let point = screenPoint(x: 150, in: tabBar)
        #expect(NativeTabBarHitTesting.hit(in: tabBar, buttons: buttons, atScreenPoint: point)?.index == 1)
    }

    @Test
    func hiddenTabBarAndHiddenAncestorsCannotCaptureClicks() {
        let (window, tabBar, buttons) = makeTabBar()
        defer { window.close() }
        let point = screenPoint(x: 50, in: tabBar)
        tabBar.isHidden = true
        #expect(NativeTabBarHitTesting.hit(in: tabBar, buttons: buttons, atScreenPoint: point) == nil)
        tabBar.isHidden = false
        window.contentView?.isHidden = true
        #expect(NativeTabBarHitTesting.hit(in: tabBar, buttons: buttons, atScreenPoint: point) == nil)
    }

    @Test
    func hiddenButtonDoesNotChangeOtherTabsIndices() {
        let (window, tabBar, buttons) = makeTabBar()
        defer { window.close() }
        buttons[0].isHidden = true
        #expect(NativeTabBarHitTesting.hit(
            in: tabBar, buttons: buttons, atScreenPoint: screenPoint(x: 50, in: tabBar)) == nil)
        #expect(NativeTabBarHitTesting.hit(
            in: tabBar, buttons: buttons, atScreenPoint: screenPoint(x: 150, in: tabBar))?.index == 1)
    }

    @Test
    func clicksOutsideTabBarDoNotHitRetainedTabGeometry() {
        let (window, tabBar, buttons) = makeTabBar()
        defer { window.close() }
        let point = screenPoint(x: 250, in: tabBar)
        #expect(NativeTabBarHitTesting.hit(in: tabBar, buttons: buttons, atScreenPoint: point) == nil)
    }

    private func makeTabBar() -> (NSWindow, NSView, [NSView]) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 200, width: 300, height: 150),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let tabBar = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        window.contentView?.addSubview(tabBar)
        let buttons = (0..<2).map { index in
            NSView(frame: NSRect(x: index * 100, y: 0, width: 100, height: 30))
        }
        buttons.forEach { tabBar.addSubview($0) }
        return (window, tabBar, buttons)
    }

    private func screenPoint(x: CGFloat, in tabBar: NSView) -> NSPoint {
        let point = tabBar.convert(NSPoint(x: x, y: 15), to: nil)
        return tabBar.window!.convertPoint(toScreen: point)
    }
}
