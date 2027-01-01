import AppKit

/// Native tab geometry is only interactive while its view hierarchy is visible.
enum NativeTabBarHitTesting {
    static func hit(
        in tabBar: NSView,
        buttons: [NSView],
        atScreenPoint screenPoint: NSPoint
    ) -> (index: Int, tabButton: NSView)? {
        guard !tabBar.isHiddenOrHasHiddenAncestor, let window = tabBar.window else { return nil }
        let locationInWindow = window.convertPoint(fromScreen: screenPoint)
        guard tabBar.bounds.contains(tabBar.convert(locationInWindow, from: nil)) else { return nil }
        for (index, button) in buttons.enumerated() {
            guard !button.isHiddenOrHasHiddenAncestor else { continue }
            if button.bounds.contains(button.convert(locationInWindow, from: nil)) {
                return (index, button)
            }
        }
        return nil
    }
}
