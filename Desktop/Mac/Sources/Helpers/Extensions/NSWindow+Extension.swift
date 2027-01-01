import AppKit

extension NSWindow {
    /// Get the CGWindowID type for the window (used for low level CoreGraphics APIs).
    var cgWindowId: CGWindowID? {
        // "If the window doesn’t have a window device, the value of this
        // property is equal to or less than 0." - Docs. In practice I've
        // found this is true if a window is not visible.
        guard windowNumber > 0 else { return nil }
        return CGWindowID(windowNumber)
    }

    /// Resolve the selected native tab's display before falling back to frame overlap.
    var managedSizingScreen: NSScreen? {
        let selectedWindow = tabGroup?.selectedWindow ?? self
        if let screen = selectedWindow.screen ?? screen { return screen }
        let screens = NSScreen.screens
        if let index = TerminalWindowGeometry.screenIndex(
            for: selectedWindow.frame, visibleFrames: screens.map(\.visibleFrame)) {
            return screens[index]
        }
        return NSScreen.main
    }

    /// Constrain managed changes against one captured display, including all four edges.
    func constrainToScreen() {
        guard let screen = managedSizingScreen else { return }
        let windowFrame = TerminalWindowGeometry.constrained(frame, to: screen.visibleFrame)
        if windowFrame != frame {
            setFrame(windowFrame, display: true)
        }
    }
}

// MARK: Native Tabbing

extension NSWindow {
    /// True if this is the first window in the tab group.
    var isFirstWindowInTabGroup: Bool {
        guard let firstWindow = tabGroup?.windows.first else { return true }
        return firstWindow === self
    }

    /// Wraps `addTabbedWindow` with an Objective-C exception catcher because AppKit can
    /// throw NSExceptions in visual tab picker flows. Swift cannot safely recover from
    /// those exceptions, so we route through Obj-C and log a recoverable failure.
    @discardableResult
    func addTabbedWindowSafely(
        _ child: NSWindow,
        ordered: NSWindow.OrderingMode
    ) -> Bool {
        var error: NSError?
        let success = GhosttyAddTabbedWindowSafely(self, child, ordered.rawValue, &error)
        if let error {
            Ghostty.logger.error("addTabbedWindow failed: \(error.localizedDescription, privacy: .public)")
        }

        return success
    }

    /// Appends `windows` as native tabs after `self`, preserving their exact array order.
    ///
    /// AppKit's `addTabbedWindow(_:ordered: .above)` inserts the child immediately after
    /// the receiver rather than at the end of the tab group, so calling it repeatedly on
    /// the same base window reverses every tab after index 0 (`[A, B, C, D]` -> `[A, D, C, B]`).
    /// Advancing the anchor to each newly attached window preserves `[A, B, C, D]` verbatim.
    @MainActor
    @discardableResult
    func appendTabbedWindowsInOrder(_ windows: [NSWindow]) -> (attached: [NSWindow], failed: [NSWindow]) {
        var anchor = self
        var attached: [NSWindow] = []
        var failed: [NSWindow] = []
        for tabWindow in windows {
            if anchor.addTabbedWindowSafely(tabWindow, ordered: .above) {
                attached.append(tabWindow)
                anchor = tabWindow
            } else {
                failed.append(tabWindow)
            }
        }
        return (attached, failed)
    }
}

extension NSWindowController {
    /// Wraps `showWindow` with an Objective-C exception catcher because selecting
    /// a tab can raise an AppKit fullscreen window-stack exception.
    @discardableResult
    func showWindowSafely(_ sender: Any?) -> Bool {
        var error: NSError?
        let success = GhosttyShowWindowSafely(self, sender, &error)
        if let error {
            Ghostty.logger.error("showWindow failed: \(error.localizedDescription, privacy: .public)")
        }

        return success
    }
}

/// Native tabbing private API usage. :(
extension NSWindow {
    var titlebarView: NSView? {
        // In normal window, `NSTabBar` typically appears as a subview of `NSTitlebarView` within `NSThemeFrame`.
        // In fullscreen, the system creates a dedicated fullscreen window and the view hierarchy changes;
        // in that case, the `titlebarView` is only accessible via a reference on `NSThemeFrame`.
        // ref: https://github.com/mozilla-firefox/firefox/blob/054e2b072785984455b3b59acad9444ba1eeffb4/widget/cocoa/nsCocoaWindow.mm#L7205
        guard let themeFrameView = contentView?.rootView else { return nil }
        guard themeFrameView.responds(to: Selector(("titlebarView"))) else { return nil }
        return themeFrameView.value(forKey: "titlebarView") as? NSView
    }

    /// Returns the [private] NSTabBar view, if it exists.
    var tabBarView: NSView? {
        titlebarView?.firstDescendant(withClassName: "NSTabBar")
    }

    /// Returns tab button views in visual order from left to right.
    func tabButtonsInVisualOrder() -> [NSView] {
        guard let tabBarView else { return [] }
        return tabBarView
            .descendants(withClassName: "NSTabButton")
            .sorted { $0.frame.minX < $1.frame.minX }
    }

    /// Returns the visual tab index and matching tab button at the given screen point.
    func tabButtonHit(atScreenPoint screenPoint: NSPoint) -> (index: Int, tabButton: NSView)? {
        guard (windowController as? TerminalController)?.usesVerticalTabs != true,
              let tabBarView else { return nil }
        // Fullscreen tab bars can belong to a separate AppKit window.
        return NativeTabBarHitTesting.hit(
            in: tabBarView,
            buttons: tabButtonsInVisualOrder(),
            atScreenPoint: screenPoint)
    }

    /// Returns the index of the tab button at the given screen point, if any.
    func tabIndex(atScreenPoint screenPoint: NSPoint) -> Int? {
        tabButtonHit(atScreenPoint: screenPoint)?.index
    }
}
