import AppKit
import AdeckHUD
import Foundation

/// AgenticLauncher 的单例入口。
///
/// 由 `AppDelegate` 在 `applicationDidFinishLaunching` 里调用 `ALManager.shared.start()`，
/// 之后通过 `NotificationCenter` 上的 `.agenticLauncherToggle` 通知触发面板。
///
/// 阶段 1 只连通 Notification -> `ALController.toggle()`；全局热键的分发在阶段 2
/// 借助 Ghostty 现有的 keybind 机制（`GlobalEventTap`）挂进来，不重复引入
/// Carbon RegisterEventHotKey 依赖。
@MainActor
final class ALManager {
    static let shared = ALManager()

    static let enabledKey = "AgenticLauncherEnabled"

    private var controller: ALController?
    private var observer: NSObjectProtocol?
    private var showObserver: NSObjectProtocol?
    private var hotkeyReloadObserver: NSObjectProtocol?
    private var featuresReloadObserver: NSObjectProtocol?
    private var openConversationObserver: NSObjectProtocol?
    private var catalogCommandObserver: NSObjectProtocol?
    private var backupObservers: [NSObjectProtocol] = []
    private var pendingHotkeyConflictCheck = false

    private static var shouldRegisterGlobalHotkeys: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["ADECK_ENABLE_DEBUG_GLOBAL_HOTKEYS"] == "1"
        #else
        return true
        #endif
    }

    private init() {
        UserDefaults.standard.register(defaults: [Self.enabledKey: true])
    }

    /// Called once by AppDelegate after Ghostty is ready. Idempotent.
    func start(ghostty: Ghostty.App, checkHotkeyConflict: Bool = true) {
        // Skip starting background launcher components when disabled in Settings.
        if UserDefaults.standard.object(forKey: Self.enabledKey) != nil,
           UserDefaults.standard.bool(forKey: Self.enabledKey) == false {
            return
        }
        guard observer == nil else { return }
        if controller == nil {
            controller = ALController(ghostty)
        }
        observer = NotificationCenter.default.addObserver(
            forName: .agenticLauncherToggle,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.controller?.toggle() }
        }
        showObserver = NotificationCenter.default.addObserver(
            forName: .agenticLauncherShow,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.controller?.show() }
        }
        // Clicking our AI conversation in the AdeckHUD notch opens the launcher
        // chat detail for it (posted by NotchPanelView for source "askai").
        openConversationObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("dev.adeck.mac.agenticLauncher.openConversation"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let idStr = note.userInfo?["id"] as? String, !idStr.isEmpty else { return }
            Task { @MainActor in self?.controller?.openConversation(id: idStr) }
        }
        // Clipboard monitor: controlled by AgenticLauncher.clipboardMonitorEnabled (default true).
        if UserDefaults.standard.object(forKey: "AgenticLauncher.clipboardMonitorEnabled") == nil ||
           UserDefaults.standard.bool(forKey: "AgenticLauncher.clipboardMonitorEnabled") {
            ALClipboardMonitor.shared.start()
        }
        // Global hotkeys and system-wide keyboard event taps are skipped in Debug
        // builds by default so Debug never steals Release's global shortcuts.
        // Set ADECK_ENABLE_DEBUG_GLOBAL_HOTKEYS=1 to opt in while debugging hotkeys.
        if Self.shouldRegisterGlobalHotkeys {
            // Text snippet expander: controlled by AgenticLauncher.snippetExpanderEnabled (default true).
            if UserDefaults.standard.object(forKey: "AgenticLauncher.snippetExpanderEnabled") == nil ||
               UserDefaults.standard.bool(forKey: "AgenticLauncher.snippetExpanderEnabled") {
                ALSnippetExpander.shared.start()
            }
            // Global hotkeys (default Cmd+Opt+Space). Reloaded via .agenticLauncherHotkeyDidChange.
            ALHotkey.shared.install()
            QPHotkeyCenter.shared.install()
            QPHyperKey.shared.start()
        }
        backupObservers = [
            NotificationCenter.default.addObserver(
                forName: Notification.Name("dev.adeck.mac.agenticLauncherExportSettings"),
                object: nil, queue: .main
            ) { _ in Task { @MainActor in QPBackup.exportSettings() } },
            NotificationCenter.default.addObserver(
                forName: Notification.Name("dev.adeck.mac.agenticLauncherImportSettings"),
                object: nil, queue: .main
            ) { _ in Task { @MainActor in QPBackup.importSettings() } },
        ]
        catalogCommandObserver = NotificationCenter.default.addObserver(
            forName: .agenticLauncherCatalogCommand,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?["id"] as? String,
                  let id = QPCommandID(rawValue: raw)
            else { return }
            Task { @MainActor in self?.controller?.runCatalogCommand(id) }
        }
        // Check for conflicts with macOS symbolic hotkeys on startup when global hotkeys are active.
        // Defer prompting during silent login-item launches so Settings does not pop up on boot.
        if Self.shouldRegisterGlobalHotkeys {
            if checkHotkeyConflict {
                pendingHotkeyConflictCheck = false
                HotkeyConflictDetector.checkAndPromptIfConflict()
            } else {
                pendingHotkeyConflictCheck = true
            }
        }
        if hotkeyReloadObserver == nil {
            hotkeyReloadObserver = NotificationCenter.default.addObserver(
                forName: .agenticLauncherHotkeyDidChange,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    guard Self.shouldRegisterGlobalHotkeys else { return }
                    ALHotkey.shared.reload()
                    QPHotkeyCenter.shared.reload()
                    QPHyperKey.shared.reload()
                }
            }
            featuresReloadObserver = NotificationCenter.default.addObserver(
                forName: .agenticLauncherFeaturesDidChange,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    guard Self.shouldRegisterGlobalHotkeys else { return }
                    QPHotkeyCenter.shared.reload()
                    QPHyperKey.shared.reload()
                }
            }
        }
    }

    func stop() {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        if let obs = showObserver {
            NotificationCenter.default.removeObserver(obs)
            showObserver = nil
        }
        if let obs = hotkeyReloadObserver {
            NotificationCenter.default.removeObserver(obs)
            hotkeyReloadObserver = nil
        }
        if let obs = featuresReloadObserver {
            NotificationCenter.default.removeObserver(obs)
            featuresReloadObserver = nil
        }
        if let obs = openConversationObserver {
            NotificationCenter.default.removeObserver(obs)
            openConversationObserver = nil
        }
        ALClipboardMonitor.shared.stop()
        ALSnippetExpander.shared.stop()
        ALHotkey.shared.uninstall()
        QPHotkeyCenter.shared.uninstall()
        QPHyperKey.shared.stop()
        if let obs = catalogCommandObserver {
            NotificationCenter.default.removeObserver(obs)
            catalogCommandObserver = nil
        }
        for obs in backupObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        backupObservers = []
        pendingHotkeyConflictCheck = false
    }

    /// Runs a hotkey conflict check that was deferred during a silent login-item launch.
    func runDeferredHotkeyConflictCheckIfNeeded() {
        guard pendingHotkeyConflictCheck, Self.shouldRegisterGlobalHotkeys else { return }
        pendingHotkeyConflictCheck = false
        HotkeyConflictDetector.checkAndPromptIfConflict()
    }

    /// Toggle the launcher panel directly (for menu items or debugging).
    func toggle() {
        controller?.toggle()
    }

    /// Returns the launcher controller, creating it on demand if needed.
    func ensureController(ghostty: Ghostty.App) -> ALController {
        if let controller { return controller }
        let created = ALController(ghostty)
        self.controller = created
        return created
    }

    /// Toggles the embedded Launcher Terminal (replacing the deprecated Quick Terminal).
    func toggleQuickTerminal(ghostty: Ghostty.App) {
        ensureController(ghostty: ghostty).toggleQuickTerminal()
    }

    /// Opens the embedded Launcher Terminal and returns its controller.
    @discardableResult
    func openQuickTerminal(ghostty: Ghostty.App) -> ALController {
        let controller = ensureController(ghostty: ghostty)
        controller.openQuickTerminal()
        return controller
    }

    /// Returns snapshots of all live embedded Launcher terminal tabs for resource attribution.
    func launcherTabResourceSnapshots() -> [ALController.LauncherTabResourceSnapshot] {
        controller?.launcherTabResourceSnapshots() ?? []
    }

    /// Shows the Launcher panel focused on the requested embedded terminal tab.
    func focusLauncherTab(id: UUID) {
        controller?.focusLauncherTab(id: id)
    }

    /// Releases GPU swap-chain buffers for hidden embedded Launcher terminal tabs.
    func releaseHiddenLauncherRenderTargets() -> Int {
        controller?.releaseHiddenLauncherRenderTargets() ?? 0
    }

}

extension Notification.Name {
    /// Toggles the AgenticLauncher panel.
    static let agenticLauncherToggle = Notification.Name("dev.adeck.mac.agenticLauncherToggle")

    /// Shows the AgenticLauncher panel.
    static let agenticLauncherShow = Notification.Name("dev.adeck.mac.agenticLauncherShow")

    /// Broadcast when the embedded Launcher Terminal's visibility changes.
    static let launcherTerminalDidChangeVisibility =
        Notification.Name("dev.adeck.mac.launcherTerminalDidChangeVisibility")

    /// Broadcast after the QuickPalette hotkey changes.
    static let agenticLauncherHotkeyDidChange = Notification.Name("dev.adeck.mac.agenticLauncherHotkeyDidChange")

    /// Requests that Quick Terminal run the command in `userInfo["text"]`.
    static let agenticLauncherRunCommand = Notification.Name("dev.adeck.mac.agenticLauncherRunCommand")

    /// QuickPalette feature toggles changed (hyper key, extra hotkeys, etc.).
    static let agenticLauncherFeaturesDidChange = Notification.Name("dev.adeck.mac.agenticLauncherFeaturesDidChange")
}
