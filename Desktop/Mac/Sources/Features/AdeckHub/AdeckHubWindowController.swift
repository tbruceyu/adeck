#if os(macOS)
import AdeckHUD
import AppKit
import SwiftUI

/// Standalone titled macOS window controller for the open-source Adeck Hub
/// workbench. Keeps standard macOS close/minimize/zoom traffic lights and
/// follows the active light/dark theme automatically.
@MainActor
final class AdeckHubWindowController: NSWindowController {
    static let shared = AdeckHubWindowController()

    private init() {
        let hosting = NSHostingController(rootView: AdeckHubView())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Adeck Hub")
        window.minSize = NSSize(width: 760, height: 520)
        window.center()
        window.isReleasedWhenClosed = false
        window.contentViewController = hosting
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show() {
        CloudExtensionBootstrap.registerIfAvailable()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
#endif
