import AppKit
import SwiftUI

/// Drives settings navigation so external features can open a specific page and
/// pass contextual highlighting to that page.
@MainActor
final class SettingsNavigation: ObservableObject {
    @Published var page: SettingsPage = .general
    @Published var quickPaletteTab: QuickPaletteSettingsTab = .overview
    @Published var searchQuery: String = ""
    @Published var filePreviewFormat: String?
    /// Non-nil when QuickPalette shortcuts should show a conflict warning.
    @Published var hotkeyConflict: String?
}

@MainActor
class SettingsWindowController {
    static let shared = SettingsWindowController()
    private var window: NSWindow?
    let navigation = SettingsNavigation()
    let terminalSettings = TerminalSettingsIntegration()
    let remoteAccess = RemoteAccessIntegration()
    var adeckDaemonSettingsViewProvider: (() -> AnyView)?
    var openScheduledTasksInSettings: (() -> Void)?
    var openScheduledTasksInBotsWindow: (() -> Void)?
    private lazy var terminalSettingsModel = TerminalSettingsViewModel(integration: terminalSettings)

    private var closeObserver: NSObjectProtocol?

    private func clearCloseObserver() {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
    }

    /// Reloads terminal settings from disk when an external writer (such as
    /// `adeck +ctl config set`) updates the Ghostty config file while the
    /// Settings window is open.
    func refreshTerminalSettingsFromDisk() {
        terminalSettingsModel.reload()
    }

    /// Opens Settings focused on QuickPalette -> General & Hotkey and highlights
    /// the conflicting system shortcut. Called by HotkeyConflictDetector.
    func presentHotkeyConflict(_ sourceName: String) {
        navigation.hotkeyConflict = sourceName
        navigation.quickPaletteTab = .overview
        show(initialPage: .quickPalette)
    }

    func show(initialPage: SettingsPage? = nil) {
        if initialPage != .terminalFilePreview {
            navigation.filePreviewFormat = nil
        }
        if let initialPage {
            navigation.searchQuery = ""
            if initialPage == .adeckDaemon && !ExperimentalFeaturesSettings.isAdeckDaemonEnabled() {
                navigation.page = .experimental
            } else {
                navigation.page = initialPage
            }
        }
        // Refresh from disk on open so hand-edited config changes stay in sync.
        terminalSettingsModel.reloadIfClean()

        // Adeck owns the app's activation policy and Dock presence.
        if let window = window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let settingsView = SettingsView(
            navigation: navigation,
            terminalModel: terminalSettingsModel,
            remoteAccess: remoteAccess,
            adeckDaemonSettingsViewProvider: adeckDaemonSettingsViewProvider
        )
        .tint(AdeckHighlight.accent)
        .onExitCommand { [weak self] in
            guard let self else { return }
            if !self.navigation.searchQuery.isEmpty {
                self.navigation.searchQuery = ""
            } else {
                self.window?.performClose(nil)
            }
        }
        let hostingView = NSHostingView(rootView: settingsView)

        let screen = NSScreen.main ?? NSScreen.screens.first
        let screenW = screen?.frame.width ?? 1440
        let screenH = screen?.frame.height ?? 900
        let winW = min(880, screenW * 0.65)
        let winH = min(680, screenH * 0.74)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: winW, height: winH),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titleVisibility = .hidden
        window.title = L10n.shared["settings_title"]
        window.backgroundColor = .windowBackgroundColor
        window.contentView = hostingView
        window.contentMinSize = NSSize(width: min(700, screenW * 0.48), height: min(500, screenH * 0.48))

        window.center()
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // Release the window reference on close. Adeck owns the activation
        // policy, so we must not flip it back to .accessory here.
        clearCloseObserver()
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.terminalSettingsModel.flushPendingAutoSave()
                self?.window = nil
                self?.clearCloseObserver()
            }
        }

        self.window = window
    }

    static func bundleAppIcon() -> NSImage {
        let image = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        image.size = NSSize(width: 256, height: 256)
        return image
    }
}
