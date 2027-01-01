import AppKit
import AdeckHUD
import os
import SwiftUI

/// How the preview's "Open" button (and the non-previewable fallback) should
/// open a file with the system — mirroring the terminal's normal click.
enum FilePreviewRoutingDecision: Equatable {
    case preview
    case systemOpen
    case none
}

enum SystemOpenKind: String, Codable, Equatable, Sendable {
    /// Open with the default application (same as a plain URL/file click).
    case auto
    /// Open with the user's text editor (used for `open_url` text kind).
    case text
}

/// Standard macOS document-style window hosting the multi-tab Winc workspace.
/// Uses normal window level and hides AppKit's native titlebar chrome (following
/// `HiddenTitlebarTerminalWindow`) so `WincWorkspaceTabBarView` renders its own
/// traffic lights, tabs, drag area, and right-side toolbar identically in both
/// windowed and full-screen modes without `NSTitlebarContainerView` interference.
private final class FilePreviewWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    func applyHiddenTitlebar() {
        toolbar = nil
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        tabbingMode = .disallowed
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true

        if let themeFrame = contentView?.superview {
            if let titlebarContainer = themeFrame.firstDescendant(withClassName: "NSTitlebarContainerView") {
                titlebarContainer.isHidden = true
            }
            if #available(macOS 27, *),
               let scrollPocket = themeFrame.firstDescendant(withClassName: "NSScrollPocket") {
                scrollPocket.isHidden = true
            }
        }
    }

    func updateWincFrameBackground() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        backgroundColor = AdeckTerminalTheme.nsFrameBackgroundColor(isDark: isDark)
    }
}

enum FilePreviewFindShortcut: Equatable {
    case open
    case nextMatch
    case previousMatch
    case toggleMatchCase
    case toggleMatchWholeWord
    case toggleRegularExpression
    case toggleFindInSelection
}

enum FilePreviewKeyboardRouting {
    private static let shortcutModifiers: NSEvent.ModifierFlags = [
        .command,
        .control,
        .option,
        .shift,
    ]

    static func isCopyShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == 8 else { return false }
        let modifiers = event.modifierFlags.intersection(shortcutModifiers)
        return modifiers == .command || modifiers == .control
    }

    @MainActor
    static func routeCopy(_ event: NSEvent) -> Bool {
        guard isCopyShortcut(event) else { return false }
        return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
    }

    /// Match VS Code-style Find shortcuts (`Cmd+F`, `Cmd+G`, `Shift+Cmd+G`,
    /// `Option+Cmd+C/W/R/L`) in a layout- and IME-resilient way.
    static func findAction(for event: NSEvent) -> FilePreviewFindShortcut? {
        guard event.type == .keyDown else { return nil }
        let modifiers = event.modifierFlags.intersection(shortcutModifiers)
        guard let letter = normalizedLetter(for: event) else { return nil }

        if modifiers == .command {
            switch letter {
            case "f": return .open
            case "g": return .nextMatch
            default: return nil
            }
        }
        if modifiers == [.command, .shift] {
            return letter == "g" ? .previousMatch : nil
        }
        if modifiers == [.command, .option] {
            switch letter {
            case "c": return .toggleMatchCase
            case "w": return .toggleMatchWholeWord
            case "r": return .toggleRegularExpression
            case "l": return .toggleFindInSelection
            default: return nil
            }
        }
        return nil
    }

    private static func normalizedLetter(for event: NSEvent) -> Character? {
        if let reported = event.charactersIgnoringModifiers,
           reported.count == 1,
           let ch = reported.first,
           ch.isASCII,
           ch.isLetter {
            return Character(ch.lowercased())
        }
        if let ascii = KeyboardLayout.asciiCapableCharacter(forKeyCode: event.keyCode),
           ascii.isASCII,
           ascii.isLetter {
            return Character(ascii.lowercased())
        }
        switch event.keyCode {
        case 3: return "f"
        case 5: return "g"
        case 8: return "c"
        case 13: return "w"
        case 15: return "r"
        case 37: return "l"
        default: return nil
        }
    }
}

/// Owns the single reusable file-preview floating window. Presenting a new file
/// reuses the same panel. Closing happens on Esc or the "×"/"Open" buttons.
@MainActor
final class FilePreviewController: NSObject {
    static let shared = FilePreviewController()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "FilePreview"
    )

    private var panel: FilePreviewWindow?
    private let workspace = WincWorkspaceController()
    private var hasAttachedWorkspaceView = false
    private var keyMonitor: Any?
    private var hasPositioned = false
    private var themeObserver: NSObjectProtocol?

    override init() {
        super.init()
        workspace.delegate = self
        themeObserver = NotificationCenter.default.addObserver(
            forName: AdeckTerminalTheme.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let panel = self.panel else { return }
                IsolatedPreviewHost.applyChrome(to: panel)
                panel.updateWincFrameBackground()
            }
        }
    }

    // MARK: Presenting

    /// Present a preview for `url`. File type detection and payload I/O run
    /// off the main actor. If the file isn't previewable and
    /// `fallbackToSystemOpen` is set, the system opener runs instead.
    func present(
        url: URL,
        systemOpenKind: SystemOpenKind = .auto,
        over anchor: NSWindow? = nil,
        fallbackToSystemOpen: Bool = false,
        lineRange: FileLineRange? = nil
    ) {
        let anchorWindow = (anchor === panel) ? nil : anchor
        Task {
            let kind = await FilePreviewKind.detectOffMain(for: url)
            switch Self.routingDecision(
                url: url,
                kind: kind,
                fallbackToSystemOpen: fallbackToSystemOpen
            ) {
            case .preview:
                guard let kind else { return }
                presentInProcess(
                    url: url,
                    kind: kind,
                    systemOpenKind: systemOpenKind,
                    over: anchorWindow,
                    lineRange: lineRange
                )
            case .systemOpen:
                FilePreviewController.systemOpen(url, kind: systemOpenKind)
            case .none:
                break
            }
        }
    }

    static func routingDecision(
        url: URL? = nil,
        kind: FilePreviewKind?,
        fallbackToSystemOpen: Bool,
        defaults: UserDefaults = .standard
    ) -> FilePreviewRoutingDecision {
        guard let kind else { return fallbackToSystemOpen ? .systemOpen : .none }
        let enabled = if let url {
            FilePreviewSettings.isEnabled(
                format: FilePreviewKind.settingsFormat(for: url),
                category: kind.settingsCategory,
                defaults: defaults
            )
        } else {
            FilePreviewSettings.isEnabled(kind.settingsCategory, defaults: defaults)
        }
        if enabled { return .preview }
        return fallbackToSystemOpen ? .systemOpen : .none
    }

    /// Show the preview in this process, either inside the current terminal
    /// window's top tab bar (when embedded tool tabs are enabled) or inside
    /// the shared multi-tab floating Winc workspace window.
    func presentInProcess(
        url: URL,
        kind: FilePreviewKind,
        systemOpenKind: SystemOpenKind = .auto,
        over anchor: NSWindow? = nil,
        frame: NSRect? = nil,
        lineRange: FileLineRange? = nil
    ) {
        if frame == nil,
           EmbeddedToolTabManager.shared.openFilePreview(
               url: url,
               kind: kind,
               systemOpenKind: systemOpenKind,
               lineRange: lineRange,
               over: anchor
           ) {
            return
        }
        presentInFloatingWindow(
            url: url,
            kind: kind,
            systemOpenKind: systemOpenKind,
            over: anchor,
            frame: frame,
            lineRange: lineRange
        )
    }

    func presentInFloatingWindow(
        url: URL,
        kind: FilePreviewKind,
        systemOpenKind: SystemOpenKind = .auto,
        over anchor: NSWindow? = nil,
        frame: NSRect? = nil,
        lineRange: FileLineRange? = nil
    ) {
        let wasVisible = panel?.isVisible == true
        workspace.openTab(
            url: url,
            kind: kind,
            systemOpenKind: systemOpenKind,
            lineRange: lineRange
        )

        let panel = self.panel ?? makePanel()
        self.panel = panel
        IsolatedPreviewHost.applyChrome(to: panel)
        panel.updateWincFrameBackground()
        panel.title = workspace.activeTab?.fileName ?? url.lastPathComponent

        if !hasAttachedWorkspaceView {
            let root = WincWorkspaceView(
                workspace: workspace,
                chromeMode: .floatingWindow
            )
            let hosting = NSHostingView(rootView: root)
            hosting.autoresizingMask = [.width, .height]
            hosting.safeAreaRegions = []
            panel.contentView = hosting
            hasAttachedWorkspaceView = true
        }
        panel.applyHiddenTitlebar()
        workspace.isFullScreen = panel.styleMask.contains(.fullScreen)
        workspace.isWindowActive = true

        if !wasVisible {
            let anchorWindow = (anchor === panel) ? nil : anchor
            position(panel, over: anchorWindow, frame: frame)
        }

        if panel.isMiniaturized {
            panel.deminiaturize(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        installKeyMonitor()
    }

    func requestClose() {
        guard workspace.confirmCloseAllTabs() else { return }
        close()
    }

    func close() {
        removeKeyMonitor()
        workspace.reset()
        Self.logger.info("closing file preview window")
        panel?.orderOut(nil)
    }

    // MARK: Window setup

    private func makePanel() -> FilePreviewWindow {
        let window = FilePreviewWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.identifier = .init(rawValue: "dev.adeck.mac.filePreview")
        window.level = .normal
        window.isReleasedWhenClosed = false
        window.applyHiddenTitlebar()
        // The header (WindowTitleBarArea) handles dragging + double-click zoom,
        // so we don't want the whole background (image/web content) to move the
        // window.
        window.isMovableByWindowBackground = false
        window.collectionBehavior = [.fullScreenPrimary, .moveToActiveSpace]
        window.delegate = self
        return window
    }

    private func position(_ panel: NSWindow, over anchor: NSWindow?, frame: NSRect? = nil) {
        if let anchor {
            place(panel, over: anchor.frame)
        } else if let frame {
            place(panel, over: frame)
        } else if !hasPositioned {
            if let screen = NSScreen.main {
                let v = screen.visibleFrame
                let width = min(max(v.width * 0.5, 560), 1100)
                let height = min(max(v.height * 0.7, 420), 900)
                panel.setFrame(
                    NSRect(x: v.midX - width / 2, y: v.midY - height / 2, width: width, height: height),
                    display: true)
            }
            hasPositioned = true
        }
    }

    private func place(_ panel: NSWindow, over anchor: NSRect) {
        let width = min(max(anchor.width * 0.72, 560), 1100)
        let height = min(max(anchor.height * 0.8, 420), 900)
        let x = anchor.midX - width / 2
        let y = anchor.midY - height / 2
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        hasPositioned = true
    }

    // MARK: Keyboard handling

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Scope preview shortcuts to this key panel so terminal keybindings
            // in the parent process remain untouched.
            guard let self, self.panel?.isKeyWindow == true else { return event }
            if self.workspace.handleKeyEvent(event, in: self.panel, chromeMode: .floatingWindow) {
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    // MARK: System open (shared with the terminal fallback)

    /// Open a file with the system asynchronously so LaunchServices never blocks the main thread.
    nonisolated static func systemOpen(_ url: URL, kind: SystemOpenKind) {
        let config = NSWorkspace.OpenConfiguration()
        // Never route video files to a text editor fallback even if Ghostty
        // passed `.text`; let LaunchServices launch the system video player.
        if url.isFileURL && FilePreviewKind.isVideoURL(url) {
            NSWorkspace.shared.open(url, configuration: config) { _, _ in }
            return
        }
        switch kind {
        case .text:
            Task.detached(priority: .userInitiated) {
                let editor = NSWorkspace.shared.defaultApplicationURL(forExtension: url.pathExtension)
                    ?? NSWorkspace.shared.defaultTextEditor
                if let editor {
                    NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: config) { _, _ in }
                } else {
                    NSWorkspace.shared.open(url, configuration: config) { _, _ in }
                }
            }
        case .auto:
            NSWorkspace.shared.open(url, configuration: config) { _, _ in }
        }
    }
}

extension FilePreviewController: WincWorkspaceDelegate {
    func workspace(
        _ workspace: WincWorkspaceController,
        openWithSystemApp url: URL,
        systemOpenKind: SystemOpenKind
    ) {
        FilePreviewController.systemOpen(url, kind: systemOpenKind)
    }

    func workspace(_ workspace: WincWorkspaceController, openPreviewSettingsFor url: URL) {
        AdeckHUDManager.shared.showFilePreviewSettings(
            format: FilePreviewKind.settingsFormat(for: url)
        )
    }

    func workspaceDidRequestCloseWindow(_ workspace: WincWorkspaceController) {
        close()
    }

    func workspaceDidRequestMinimizeWindow(_ workspace: WincWorkspaceController) {
        panel?.miniaturize(nil)
    }

    func workspaceDidRequestToggleFullScreen(_ workspace: WincWorkspaceController, zoomInstead: Bool) {
        guard let panel else { return }
        if zoomInstead && !panel.styleMask.contains(.fullScreen) {
            panel.zoom(nil)
        } else {
            panel.toggleFullScreen(nil)
        }
    }

    func workspace(_ workspace: WincWorkspaceController, activeTitleDidChange title: String) {
        panel?.title = title
    }
}

extension FilePreviewController: NSWindowDelegate {
    func windowDidBecomeKey(_ notification: Notification) {
        guard notification.object as? NSWindow === panel else { return }
        workspace.isWindowActive = true
        workspace.checkActiveTabDiskSync()
        panel?.applyHiddenTitlebar()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard notification.object as? NSWindow === panel else { return }
        workspace.isWindowActive = false
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        guard notification.object as? NSWindow === panel else { return }
        workspace.isFullScreen = true
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard notification.object as? NSWindow === panel else { return }
        workspace.isFullScreen = true
        panel?.applyHiddenTitlebar()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        guard notification.object as? NSWindow === panel else { return }
        workspace.isFullScreen = false
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard notification.object as? NSWindow === panel else { return }
        workspace.isFullScreen = false
        panel?.applyHiddenTitlebar()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === panel else { return true }
        return workspace.confirmCloseAllTabs()
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === panel else { return }
        Self.logger.info("file preview window will close")
        removeKeyMonitor()
        workspace.reset()
    }
}
