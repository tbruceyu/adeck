import AppKit
import AdeckHUD
import Darwin
import Foundation
import SwiftUI

/// Combined helper for isolated session preview sibling processes and shared
/// secondary-window terminal appearance chrome.
enum IsolatedPreviewHost {
    @MainActor private static var editShortcutMonitor: Any?
    @MainActor private static let trackedChromeWindows = NSHashTable<NSWindow>.weakObjects()
    @MainActor private static var themeChangeObserver: NSObjectProtocol?

    static var isPreviewInstance: Bool {
        AgentSessionPreviewProcess.isPreviewInstance
    }

    @MainActor
    static func startHost() {
        startParentWatchdog()
        installEditShortcutMonitor()
        // A preview host is an accessory process with no Dock presence, so
        // AppKit's transparent app lifecycle (TAL) considers it idle and
        // terminates it — taking the preview window with it. Opening a context
        // menu loads system service plug-ins, the app deactivates, and the
        // window vanished the moment a menu item was chosen. Only the parent
        // watchdog and explicit closes are allowed to end this process.
        ProcessInfo.processInfo.disableAutomaticTermination(
            "Isolated preview host must stay alive while its window is open"
        )
        ProcessInfo.processInfo.disableSuddenTermination()
        AgentSessionPreviewProcess.startHost()
    }

    /// Session previews may run in sibling processes so a hang cannot freeze
    /// the terminal. When the parent Adeck exits they must go too, otherwise
    /// the Agent details window stays on screen.
    @MainActor
    static func terminateAll() {
        AgentSessionPreviewProcess.terminateAll()
    }

    /// Close Agent details windows for sessions that belonged to a terminal
    /// pane that just went away.
    @MainActor
    static func closeSessionDetails(sessionIDs: [String]) {
        for id in sessionIDs where !id.isEmpty {
            AgentSessionPreviewProcess.terminate(sessionID: id)
        }
    }

    /// `true` when the preview's parent Adeck has exited (we have been
    /// reparented to launchd / pid 1, or to some other process).
    static func parentProcessDidExit(originalParent: pid_t, currentParent: pid_t) -> Bool {
        currentParent != originalParent
    }

    /// Isolated preview processes bypass `AppDelegate`'s main local event monitor
    /// and do not configure standard Edit menu key equivalents. Install a
    /// process-wide monitor so every window, panel, sheet, popover, and alert
    /// inside the preview process supports Cmd+C/X/V/A/Z and Shift+Cmd+Z.
    @MainActor
    private static func installEditShortcutMonitor() {
        guard editShortcutMonitor == nil else { return }
        editShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if StandardTextEditingShortcuts.route(event) {
                return nil
            }
            return event
        }
    }

    /// Poll `getppid()` off the main thread. AppKit cannot dismiss a window
    /// after the parent is already gone, so the child `_exit`s.
    private static func startParentWatchdog() {
        let parent = getppid()
        DispatchQueue.global(qos: .utility).async {
            while true {
                Thread.sleep(forTimeInterval: 0.25)
                if parentProcessDidExit(originalParent: parent, currentParent: getppid()) {
                    Darwin._exit(0)
                }
            }
        }
    }

    /// Isolated preview processes do not inherit the terminal window's forced
    /// theme, so they would otherwise follow the system (often light) appearance.
    @MainActor
    static func applyTerminalAppearance(preferredDark: Bool? = nil) {
        NSApp.appearance = resolvedAppearance(preferredDark: preferredDark)
    }

    @MainActor
    static func applyChrome(to window: NSWindow, preferredDark: Bool? = nil) {
        let appearance = resolvedAppearance(preferredDark: preferredDark)
        window.appearance = appearance
        window.backgroundColor = AdeckTerminalTheme.nsBackgroundColor(isDark: appearance.isDark)
        trackedChromeWindows.add(window)
        installThemeChangeObserverIfNeeded()
    }

    @MainActor
    private static func installThemeChangeObserverIfNeeded() {
        guard themeChangeObserver == nil else { return }
        themeChangeObserver = NotificationCenter.default.addObserver(
            forName: AdeckTerminalTheme.didChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                let appearance = resolvedAppearance()
                let bg = AdeckTerminalTheme.nsBackgroundColor(isDark: appearance.isDark)
                for window in trackedChromeWindows.allObjects {
                    window.appearance = appearance
                    window.backgroundColor = bg
                }
            }
        }
    }

    @MainActor
    static var preferredColorScheme: ColorScheme {
        resolvedAppearance().isDark ? .dark : .light
    }

    @MainActor
    static func resolvedAppearance(preferredDark: Bool? = nil) -> NSAppearance {
        if let delegate = NSApp.delegate as? AppDelegate {
            AdeckTerminalTheme.shared.sync(config: delegate.ghostty.config)
            return .matchingTerminal(
                config: delegate.ghostty.config,
                preferredDark: preferredDark
            )
        }
        if let preferredDark {
            return NSAppearance(named: preferredDark ? .darkAqua : .aqua)
                ?? NSAppearance(named: .darkAqua)!
        }
        return NSAppearance(named: .darkAqua)!
    }

    @MainActor
    static var currentChromeIsDark: Bool {
        resolvedAppearance().isDark
    }
}
