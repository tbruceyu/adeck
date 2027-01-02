import AppKit
import AdeckHUD
import Combine
import GhosttyKit
import ImageIO
import SwiftUI

enum ALEscapeFallbackPolicy {
    private static let shellNames: Set<String> = [
        "bash", "csh", "dash", "elvish", "fish", "ksh", "nu", "sh", "tcsh", "xonsh", "zsh",
    ]

    private static let loginWrapperNames: Set<String> = [
        "login",
    ]

    private static let optionsWithValues: Set<String> = [
        "-o", "+o", "-O", "+O",
        "--rcfile", "--init-file",
        "-C", "--init-command",
        "--config", "--env-config",
    ]

    static func isKnownShell(_ executablePath: String?) -> Bool {
        guard let executablePath else { return false }
        let name = normalizedExecutableName(executablePath)
        return shellNames.contains(name)
    }

    private static func isLoginWrapper(_ executablePath: String?) -> Bool {
        guard let executablePath else { return false }
        return loginWrapperNames.contains(normalizedExecutableName(executablePath))
    }

    private static func normalizedExecutableName(_ executablePath: String) -> String {
        URL(fileURLWithPath: executablePath)
            .lastPathComponent
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            .lowercased()
    }

    /// Returns true when a process is an interactive shell waiting for commands
    /// (not executing `-c <cmd>` or a script file).
    static func isIdleInteractiveShell(
        executablePath: String?,
        arguments: [String]
    ) -> Bool {
        guard isKnownShell(executablePath) else { return false }
        let args = Array(arguments.dropFirst())
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--" {
                // Arguments after `--` designate a script file when present.
                return index + 1 >= args.count
            }
            if optionsWithValues.contains(arg) {
                index += 2
                continue
            }
            if arg == "-c" || arg == "--command" || arg.hasPrefix("--command=") {
                return false
            }
            if arg.hasPrefix("--") {
                index += 1
                continue
            }
            if arg.hasPrefix("-") || arg.hasPrefix("+") {
                let flags = arg.dropFirst()
                if arg.hasPrefix("-"), flags.contains("c") {
                    return false
                }
                index += 1
                continue
            }
            // Positional argument (e.g. `bash build.sh` or `zsh script.zsh`).
            return false
        }
        return true
    }

    /// Returns true when a foreground program is running in the PTY process group.
    static func hasForegroundProgram(
        foregroundProcesses: [Ghostty.Surface.ProcessIdentity],
        fallbackExecutablePath: String?
    ) -> Bool {
        if !foregroundProcesses.isEmpty {
            let nonLogin = foregroundProcesses.filter { !isLoginWrapper($0.executablePath) }
            guard !nonLogin.isEmpty else { return true }
            return !nonLogin.allSatisfy {
                isIdleInteractiveShell(
                    executablePath: $0.executablePath,
                    arguments: $0.arguments
                )
            }
        }
        return !isKnownShell(fallbackExecutablePath)
    }

    /// Returns true when a matched Ghostty keybinding should suppress the
    /// Launcher Escape fallback.
    ///
    /// Ghostty's default macOS keymap binds `performable:escape=end_search`,
    /// and `keyIsBinding` reports matched bindings without evaluating whether a
    /// `performable` action can currently run. Ignore `performable` bindings
    /// here (active terminal search is guarded separately via `searchState`),
    /// while still honoring unconditional Escape keybindings (including leader
    /// keys and user-defined bindings).
    static func hasBlockingKeyBinding(_ bindingFlags: Ghostty.Input.BindingFlags?) -> Bool {
        guard let bindingFlags else { return false }
        return !bindingFlags.contains(.performable)
    }

    /// Returns true when plain Escape in the Launcher embedded terminal should
    /// navigate back to Launcher search instead of forwarding ESC to the PTY.
    ///
    /// Foreground programs (TUIs, CLIs, scripts, mouse-capturing apps) always
    /// receive Escape untouched. Idle shells (without a foreground program) and
    /// exited terminals return to the previous Launcher level immediately,
    /// regardless of whether OSC 133 shell integration markers are present.
    static func shouldReturn(
        foregroundProcesses: [Ghostty.Surface.ProcessIdentity],
        fallbackExecutablePath: String?,
        mouseCaptured: Bool,
        processExited: Bool,
        hasKeyBinding: Bool = false,
        hasPendingInputState: Bool = false
    ) -> Bool {
        guard !hasKeyBinding, !hasPendingInputState else { return false }
        if processExited { return true }
        guard !mouseCaptured else { return false }
        return !hasForegroundProgram(
            foregroundProcesses: foregroundProcesses,
            fallbackExecutablePath: fallbackExecutablePath
        )
    }

    /// Convenience overload when only the foreground executable path is known.
    static func shouldReturn(
        executablePath: String?,
        mouseCaptured: Bool,
        processExited: Bool,
        hasKeyBinding: Bool = false,
        hasPendingInputState: Bool = false
    ) -> Bool {
        shouldReturn(
            foregroundProcesses: [],
            fallbackExecutablePath: executablePath,
            mouseCaptured: mouseCaptured,
            processExited: processExited,
            hasKeyBinding: hasKeyBinding,
            hasPendingInputState: hasPendingInputState
        )
    }
}

enum ALPinWindowPolicy {
    static func shouldKeepVisibleOnResignKey(
        isPresentingDialog: Bool,
        hasAttachedSheet: Bool,
        showingTerminal: Bool,
        isTerminalPinnedOnTop: Bool
    ) -> Bool {
        isPresentingDialog || hasAttachedSheet || (showingTerminal && isTerminalPinnedOnTop)
    }

    static func panelLevel(
        showingTerminal: Bool,
        isTerminalPinnedOnTop: Bool
    ) -> NSWindow.Level {
        (showingTerminal && isTerminalPinnedOnTop) ? .statusBar : .floating
    }

    static func directoryPickerLevel(for panelLevel: NSWindow.Level) -> NSWindow.Level {
        NSWindow.Level(rawValue: max(NSWindow.Level.modalPanel.rawValue, panelLevel.rawValue + 1))
    }
}

enum ALLauncherTerminalTabRailLayout {
    static let expandedWidth: CGFloat = 152
    static let compactWidth: CGFloat = CGFloat(VerticalTabRailLayout.compactWidth)

    static func width(isCollapsed: Bool) -> CGFloat {
        isCollapsed ? compactWidth : expandedWidth
    }
}

enum ALVisualStyle {
    static var accent: Color { AdeckHighlight.accent }
    static var accentBright: Color { AdeckHighlight.foreground }
    static let hairline = Color.primary.opacity(0.16)
    static let outline = Color.primary.opacity(0.24)
    static let raised = Color.primary.opacity(0.025)
    static var selected: Color { AdeckHighlight.accent.opacity(0.20) }
    static let cornerRadius: CGFloat = 18

    @MainActor
    static var commandPaletteBackground: Color {
        (NSApp.delegate as? AppDelegate)?.ghostty.config.backgroundColor
            ?? Color(nsColor: .windowBackgroundColor)
    }
}

/// AgenticLauncher panel controller.
///
/// Hosts an `ALPanel` containing `ALSearchView` and uses `ALViewModel` as its
/// state source. `ALKeyMonitor` handles arrow keys, Return, and Escape. Focus
/// restoration follows QuickTerminalController: remember the frontmost app
/// before presentation and restore it when the launcher closes.
@MainActor
final class ALController: BaseTerminalController, TerminalTabNavigationHandling {
    private static let minimumPanelSize = ALPanelSizingPolicy.minimumSize
    /// Matches Raycast's default 1500 × 950 Retina window footprint.
    private static let preferredPanelSize = ALPanelSizingPolicy.defaultSize

    private var panel: ALPanel?
    private weak var searchField: NSTextField?
    private var keyMonitor: Any?
    private var commandObserver: NSObjectProtocol?
    private var launcherTabObserver: NSObjectProtocol?
    private var menuBeginObserver: NSObjectProtocol?
    private var menuEndObserver: NSObjectProtocol?
    private var isTrackingContextMenu = false
    private var conversationVisibilityCancellable: AnyCancellable?
    private weak var previousApp: NSRunningApplication?
    private let viewModel = ALViewModel()
    private var lastPostedLauncherTerminalVisible = false
    @Published fileprivate var showingTerminal = false {
        didSet {
            syncPanelPinState()
            notifyLauncherTerminalVisibilityIfNeeded()
        }
    }
    private static let tabRailCollapsedDefaultsKey = "AgenticLauncher.launcherTerminalTabRailCollapsed"

    @Published fileprivate var isLauncherTerminalPinned = false {
        didSet {
            syncPanelPinState()
        }
    }
    @Published fileprivate var isLauncherTerminalTabRailCollapsed = UserDefaults.standard.bool(
        forKey: ALController.tabRailCollapsedDefaultsKey
    ) {
        didSet {
            UserDefaults.standard.set(
                isLauncherTerminalTabRailCollapsed,
                forKey: Self.tabRailCollapsedDefaultsKey
            )
        }
    }

    /// True while the launcher panel is visible and displaying its embedded terminal.
    var isLauncherTerminalVisible: Bool {
        panel?.isVisible == true && showingTerminal
    }

    /// Snapshot of one embedded Launcher terminal tab for Global Status resource attribution.
    struct LauncherTabResourceSnapshot {
        let id: UUID
        let title: String
        let surfaces: [Ghostty.SurfaceView]
        let focusedSurface: Ghostty.SurfaceView?
    }

    /// Live terminal surfaces currently hosted by the launcher terminal tabs.
    var launcherTerminalSurfaces: [Ghostty.SurfaceView] {
        launcherTabs.flatMap { $0.surfaceTree.root?.leaves() ?? [] }
    }

    /// Returns a snapshot of every live embedded Launcher terminal tab (active and background).
    func launcherTabResourceSnapshots() -> [LauncherTabResourceSnapshot] {
        launcherTabs.map { tab in
            let surfaces = tab.surfaceTree.root?.leaves() ?? []
            let focused = surfaces.first(where: { $0.id == tab.focusedSurfaceID }) ?? surfaces.first
            return LauncherTabResourceSnapshot(
                id: tab.id,
                title: tab.title,
                surfaces: surfaces,
                focusedSurface: focused
            )
        }
    }

    /// Shows the Launcher panel and selects the specified embedded terminal tab.
    func focusLauncherTab(id: UUID) {
        guard launcherTabs.contains(where: { $0.id == id }) else { return }
        selectLauncherTab(id)
        showLauncherTerminal()
    }

    /// Releases GPU swap-chain buffers for embedded Launcher terminal surfaces
    /// that are not currently visible (panel hidden or background launcher tab).
    func releaseHiddenLauncherRenderTargets() -> Int {
        let panelShowingTerminal = isLauncherTerminalVisible
        var released = 0
        for tab in launcherTabs {
            let tabVisible = panelShowingTerminal && tab.id == selectedLauncherTabID
            guard !tabVisible else { continue }
            for view in tab.surfaceTree.root?.leaves() ?? [] {
                guard let surface = view.surface else { continue }
                ghostty_surface_set_occlusion(surface, false)
                view.isWindowVisible = false
                ghostty_surface_release_render_targets(surface, false)
                view.markBackingSurfacePurgeableVolatile()
                released += 1
            }
        }
        if panel?.isVisible != true, let contentView = panel?.contentView {
            released += BaseTerminalController.reclaimWincRenderBuffers(in: contentView)
        }
        return released
    }

    /// Each launcher terminal tab retains its own PTY tree. Only the selected
    /// tree is attached to `surfaceTree` and rendered by `TerminalView`.
    struct LauncherTab: Identifiable {
        let id: UUID
        var surfaceTree: SplitTree<Ghostty.SurfaceView>
        var focusedSurfaceID: UUID?
        var reservationDeadline: TimeInterval

        @MainActor
        var title: String {
            if let focused = surfaceTree.first(where: { $0.id == focusedSurfaceID }) {
                if !focused.title.isEmpty {
                    return focused.title
                }
                if let pwd = focused.effectivePwd, !pwd.isEmpty {
                    let folder = URL(fileURLWithPath: pwd).lastPathComponent
                    if !folder.isEmpty { return folder }
                }
            }
            return String(localized: "Launcher Terminal")
        }

        @MainActor
        var compactStatusColor: Color? {
            let leaves = surfaceTree.root?.leaves() ?? []
            guard !leaves.isEmpty else { return nil }
            let hasAttention = leaves.contains {
                Ghostty.AgentAttentionCenter.shared.contains($0.id)
            }
            let hasBell = leaves.contains { $0.bell }
            let hasUnseenCompletion = leaves.contains {
                !$0.processExited && (
                    $0.unseenAgentCompletion
                        || AdeckHUDManager.shared.hasUnseenCompletion(forSurfaceId: $0.id.uuidString)
                )
            }
            let executionStatus = WindowTabsModel.combinedExecutionStatus(
                leaves.map { WindowTabsModel.agentPresentation(for: $0).executionStatus }
            )
            return TabRailCompactMetrics.statusColor(
                hasAgentAttention: hasAttention,
                agentExecutionStatus: executionStatus,
                hasBell: hasBell,
                hasUnseenAgentCompletion: hasUnseenCompletion
            )
        }
    }

    @Published fileprivate var launcherTabs: [LauncherTab] = []
    @Published fileprivate var selectedLauncherTabID: UUID?
    private var isTransferringSurface = false
    private var hasPreparedViewModel = false
    /// True while a modal folder picker is presented, so the panel doesn't
    /// auto-hide on resign-key (the picker legitimately takes key focus).
    private var isPresentingDialog = false

    init(_ ghostty: Ghostty.App) {
        super.init(ghostty, surfaceTree: .init())
        commandObserver = NotificationCenter.default.addObserver(
            forName: .agenticLauncherRunCommand,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor in self?.runLauncherCommand(notification) }
        }
        launcherTabObserver = NotificationCenter.default.addObserver(
            forName: Ghostty.Notification.ghosttyNewTab,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor in self?.handleLauncherNewTab(notification) }
        }
        menuBeginObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.isTrackingContextMenu = true }
        }
        menuEndObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.isTrackingContextMenu = false }
        }
        conversationVisibilityCancellable = Publishers.CombineLatest(
            viewModel.$page,
            viewModel.$selectedID
        ).sink { [weak self] page, _ in
            Task { @MainActor in self?.syncVisibleConversation(page: page) }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        if let commandObserver {
            NotificationCenter.default.removeObserver(commandObserver)
        }
        if let launcherTabObserver {
            NotificationCenter.default.removeObserver(launcherTabObserver)
        }
        if let menuBeginObserver {
            NotificationCenter.default.removeObserver(menuBeginObserver)
        }
        if let menuEndObserver {
            NotificationCenter.default.removeObserver(menuEndObserver)
        }
    }

    func runCatalogCommand(_ id: QPCommandID) {
        switch QPDispatcher.runCatalog(id, vm: viewModel) {
        case .inserted:
            if panel?.isVisible != true { show() }
        case .executed, .none:
            break
        }
    }

    /// Show or hide the panel.
    func toggle() {
        if let panel, panel.isVisible {
            hide()
        } else {
            FloatingBubbleCoordinator.shared.noteFeatureUsed(FloatingBubbleID.quickPaletteSearch)
            show()
        }
    }

    /// Toggle the embedded Launcher Terminal directly (replaces legacy Quick Terminal).
    func toggleQuickTerminal() {
        if isLauncherTerminalVisible {
            hide()
        } else {
            openQuickTerminal()
        }
    }

    /// Open the embedded Launcher Terminal, creating a tab in the focused workspace if needed.
    func openQuickTerminal() {
        if hasLauncherTerminal {
            showLauncherTerminal()
        } else {
            let cwd = validatedDirectory(
                panel?.isVisible == true ? viewModel.effectiveCwd : ALWorkspace.current()
            )
            createLauncherTab(cwd: cwd)
        }
    }

    private func notifyLauncherTerminalVisibilityIfNeeded() {
        let visible = isLauncherTerminalVisible
        guard visible != lastPostedLauncherTerminalVisible else { return }
        lastPostedLauncherTerminalVisible = visible
        NotificationCenter.default.post(
            name: .launcherTerminalDidChangeVisibility,
            object: self,
            userInfo: ["visible": visible]
        )
    }

    func show() {
        let panel = panel ?? makePanel()
        self.panel = panel

        let frontmost = NSWorkspace.shared.frontmostApplication
        let wasVisible = panel.isVisible
        if !wasVisible {
            previousApp = frontmost
            viewModel.previousApp = frontmost
            viewModel.isPanelVisible = true
            // Capture the focused terminal cwd and active selection before the
            // launcher becomes key. A manual directory override lasts only for this presentation.
            viewModel.prepareIfNeeded(workspace: ALWorkspace.current())
        } else {
            viewModel.isPanelVisible = true
        }
        if !hasPreparedViewModel {
            // Restore persisted input only for the first presentation after launch.
            if viewModel.query.isEmpty,
               let saved = UserDefaults.standard.string(forKey: Self.lastQueryKey),
               !saved.isEmpty {
                viewModel.query = saved
            }
            hasPreparedViewModel = true
            viewModel.refreshForPresentationIfNeeded()
        } else if !wasVisible {
            viewModel.refreshForPresentationIfNeeded()
        }
        // The folder picker lives here because the controller owns the panel /
        // dialog focus lifecycle; the view model only requests it.
        viewModel.onPickDirectory = { [weak self] in self?.presentDirectoryPicker() }
        installKeyMonitor()

        QPInputSource.applyPaletteSource()
        let targetScreen = screenUnderMouse() ?? NSScreen.main ?? NSScreen.screens.first
        panel.updateMaxSize(for: targetScreen)
        if let targetScreen {
            if !restoreSavedFrame(panel, on: targetScreen) {
                center(panel, on: targetScreen)
            }
        } else {
            panel.center()
        }
        syncPanelPinState(on: panel)
        panel.makeKeyAndOrderFront(nil)
        if !wasVisible {
            panel.layoutIfNeeded()
            if let contentView = panel.contentView {
                BaseTerminalController.restoreWincRenderBuffers(in: contentView)
            }
        }
        notifyLauncherTerminalVisibilityIfNeeded()
        syncVisibleConversation()
        if showingTerminal,
           let surface = focusedSurface.flatMap({ surfaceTree.contains($0) ? $0 : nil })
                ?? surfaceTree.first {
            focusedSurface = surface
            focusLauncherSurface(surface)
        } else {
            focusSearchField()
        }
    }

    func hide() {
        hide(restoringPreviousApp: true)
    }

    private func hide(restoringPreviousApp: Bool) {
        removeKeyMonitor()
        guard let panel else { return }
        ALVoiceDictation.shared.stop()
        if viewModel.page == .fileSearch && viewModel.isLoadingResults {
            viewModel.stopFileSearch()
        }
        if viewModel.actionPanelPresented {
            viewModel.actionPanelPresented = false
        }
        if viewModel.directoryMenuPresented {
            viewModel.directoryMenuPresented = false
        }
        viewModel.isPanelVisible = false
        viewModel.commitPendingCalculator()
        UserDefaults.standard.set(viewModel.query, forKey: Self.lastQueryKey)
        panel.orderOut(nil)
        notifyLauncherTerminalVisibilityIfNeeded()
        AdeckHUDManager.shared.updateVisibleAgentConversation(id: nil)
        let shouldRestorePreviousApp = restoringPreviousApp && !viewModel.consumeSuppressRestorePreviousAppOnHide()
        if shouldRestorePreviousApp {
            previousApp?.activate(options: [])
        }
        previousApp = nil
        viewModel.previousApp = nil
        QPInputSource.restore()
    }

    /// Open the panel focused on a AdeckDaemon conversation's chat detail. Invoked when
    /// the user clicks the conversation's entry in the AdeckHUD notch.
    func openConversation(id: String) {
        viewModel.activeConversationID = id
        if let panel, panel.isVisible {
            // Already open — just switch to the detail (refresh keeps state).
            viewModel.refresh()
        } else {
            show()
        }
    }

    private func syncVisibleConversation(page: ALPage? = nil) {
        guard panel?.isKeyWindow == true else {
            AdeckHUDManager.shared.updateVisibleAgentConversation(id: nil)
            return
        }
        let currentPage = page ?? viewModel.page
        let conversationId: UUID?
        switch currentPage {
        case .conversation(let id):
            conversationId = UUID(uuidString: id)
        case .conversations:
            conversationId = viewModel.selectedItem.flatMap { item in
                guard item.kind == .conversation else { return nil }
                return UUID(uuidString: item.payload)
            }
        default:
            conversationId = nil
        }
        AdeckHUDManager.shared.updateVisibleAgentConversation(id: conversationId)
    }

    // MARK: - NSWindowDelegate

    override func windowDidBecomeKey(_ notification: Notification) {
        super.windowDidBecomeKey(notification)
        syncVisibleConversation()
        if !showingTerminal {
            focusSearchField()
        }
    }

    override func windowDidResignKey(_ notification: Notification) {
        super.windowDidResignKey(notification)
        if isTrackingContextMenu {
            return
        }
        AdeckHUDManager.shared.updateVisibleAgentConversation(id: nil)
        // Hide on focus loss to match Spotlight, unless a dialog/sheet is up or
        // the user pinned Launcher Terminal on top of all windows.
        if ALPinWindowPolicy.shouldKeepVisibleOnResignKey(
            isPresentingDialog: isPresentingDialog,
            hasAttachedSheet: window?.attachedSheet != nil,
            showingTerminal: showingTerminal,
            isTerminalPinnedOnTop: isLauncherTerminalPinned
        ) {
            if showingTerminal && isLauncherTerminalPinned
                && !isPresentingDialog && window?.attachedSheet == nil {
                // Focus moved intentionally to another app while pinned; avoid
                // reactivating an older app when the user manually hides later.
                previousApp = nil
                viewModel.previousApp = nil
            }
            return
        }
        hide()
    }

    override func windowDidMove(_ notification: Notification) {
        super.windowDidMove(notification)
        if let panel, notification.object as? NSWindow === panel {
            panel.updateMaxSize(for: panel.screen)
        }
        persistPanelFrame(notification)
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard sender === panel else { return frameSize }
        return ALPanelSizingPolicy.proportionalResize(
            from: sender.frame.size,
            to: frameSize,
            visibleFrame: sender.screen?.visibleFrame
        )
    }

    override func windowDidResize(_ notification: Notification) {
        super.windowDidResize(notification)
        if let panel, notification.object as? NSWindow === panel {
            panel.invalidateShadow()
        }
        persistPanelFrame(notification)
    }

    override func surfaceTreeDidChange(
        from: SplitTree<Ghostty.SurfaceView>,
        to: SplitTree<Ghostty.SurfaceView>
    ) {
        super.surfaceTreeDidChange(from: from, to: to)
        guard to.isEmpty, !from.isEmpty, !isTransferringSurface,
              let selectedID = selectedLauncherTabID,
              let removedIndex = launcherTabs.firstIndex(where: { $0.id == selectedID }) else { return }

        launcherTabs.remove(at: removedIndex)
        guard !launcherTabs.isEmpty else {
            selectedLauncherTabID = nil
            focusedSurface = nil
            showingTerminal = false
            return
        }

        let replacementIndex = min(removedIndex, launcherTabs.count - 1)
        let replacement = launcherTabs[replacementIndex]
        selectedLauncherTabID = replacement.id
        surfaceTree = replacement.surfaceTree
        focusedSurface = focusedSurface(in: replacement)
        if let focusedSurface { focusLauncherSurface(focusedSurface) }
    }

    override func newSplit(
        at _: Ghostty.SurfaceView,
        direction _: SplitTree<Ghostty.SurfaceView>.NewDirection,
        baseConfig _: Ghostty.SurfaceConfiguration? = nil
    ) -> Ghostty.SurfaceView? {
        viewModel.showSplitUnsupportedToast()
        return nil
    }

    override func performSplitAction(_ action: TerminalSplitOperation) {
        switch action {
        case .resize:
            super.performSplitAction(action)
        case .drop:
            viewModel.showSplitUnsupportedToast()
        }
    }

    private func persistPanelFrame(_ notification: Notification) {
        guard let panel, notification.object as? NSWindow === panel else { return }
        UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: Self.savedFrameKey)
    }

    // MARK: - Helpers

    /// Persist the panel position and user-selected size. Bump the version when
    /// the design baseline changes so existing installations adopt the new default.
    private static let savedFrameKey = "AgenticLauncher.savedFrame.v3"
    /// Persist the last query and restore it on reopen.
    private static let lastQueryKey = "AgenticLauncher.lastQuery"

    private func screenUnderMouse() -> NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(location) }
    }

    /// Restore the saved size and relative position on the screen containing the
    /// mouse. The saved absolute origin must never select a different display.
    private func restoreSavedFrame(_ panel: ALPanel, on targetScreen: NSScreen) -> Bool {
        guard let raw = UserDefaults.standard.string(forKey: Self.savedFrameKey) else { return false }
        let saved = NSRectFromString(raw)
        guard saved.origin.x.isFinite, saved.origin.y.isFinite,
              saved.width.isFinite, saved.height.isFinite,
              saved.width > 0, saved.height > 0 else { return false }

        panel.updateMaxSize(for: targetScreen)
        let target = targetScreen.visibleFrame
        var frame = saved
        frame.size = ALPanelSizingPolicy.normalizedSize(for: saved.size, visibleFrame: target)

        let sourceScreen = NSScreen.screens.max { lhs, rhs in
            let left = lhs.visibleFrame.intersection(saved)
            let right = rhs.visibleFrame.intersection(saved)
            return left.width * left.height < right.width * right.height
        }
        if let source = sourceScreen?.visibleFrame,
           source.intersection(saved).width * source.intersection(saved).height > 0 {
            let sourceXRange = max(source.width - saved.width, 1)
            let sourceYRange = max(source.height - saved.height, 1)
            let relativeX = min(max((saved.minX - source.minX) / sourceXRange, 0), 1)
            let relativeY = min(max((saved.minY - source.minY) / sourceYRange, 0), 1)
            frame.origin.x = target.minX + relativeX * max(target.width - frame.width, 0)
            frame.origin.y = target.minY + relativeY * max(target.height - frame.height, 0)
        } else {
            frame.origin = centeredOrigin(for: frame.size, in: target)
        }
        frame.origin.x = min(max(frame.minX, target.minX), target.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, target.minY), target.maxY - frame.height)
        if panel.frame != frame {
            panel.setFrame(frame, display: false)
        }
        return true
    }

    private var shouldFocusSearchField: Bool {
        !showingTerminal
            && !viewModel.isCreatingSnippet
            && !viewModel.actionPanelPresented
            && viewModel.activeConversationID == nil
    }

    static func isSearchFieldFocused(_ field: NSTextField, in window: NSWindow) -> Bool {
        if let editor = field.currentEditor(), window.firstResponder === editor {
            return true
        }
        return window.firstResponder === field
    }

    @discardableResult
    static func focusSearchFieldIfReady(_ field: NSTextField?, in window: NSWindow) -> Bool {
        guard window.isVisible,
              let field,
              field.window === window else { return false }
        if isSearchFieldFocused(field, in: window) {
            return true
        }
        return window.makeFirstResponder(field)
    }

    private func focusSearchField() {
        guard let panel,
              panel.isVisible,
              shouldFocusSearchField else { return }

        Self.focusSearchFieldIfReady(searchField, in: panel)

        // SwiftUI may build or update the hosting hierarchy after the panel becomes key.
        // Reassert focus on the next run-loop turn so presentation always ends
        // with the native search field as first responder.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let panel = self.panel,
                  panel.isKeyWindow,
                  self.shouldFocusSearchField else { return }
            Self.focusSearchFieldIfReady(self.searchField, in: panel)
        }
    }

    private func makePanel() -> ALPanel {
        let panel = ALPanel(contentRect: NSRect(origin: .zero, size: Self.preferredPanelSize))
        panel.delegate = self
        panel.updateMaxSize(for: screenUnderMouse() ?? NSScreen.main ?? NSScreen.screens.first)
        window = panel
        let host = NSHostingView(rootView: ALRootView(
            vm: viewModel,
            terminalController: self,
            onSearchFieldReady: { [weak self] field in
                self?.searchField = field
                self?.focusSearchField()
            },
            onDismiss: { [weak self] in self?.hide() }
        ))
        host.frame = panel.contentView?.bounds ?? .zero
        host.autoresizingMask = [.width, .height]
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layer?.cornerRadius = ALVisualStyle.cornerRadius
        host.layer?.cornerCurve = .continuous
        host.layer?.masksToBounds = true
        panel.contentView = host
        syncPanelPinState(on: panel)
        return panel
    }

    private func stepPanelScale(direction: Int) {
        guard let panel else { return }
        let screen = panel.screen ?? screenUnderMouse() ?? NSScreen.main ?? NSScreen.screens.first
        panel.updateMaxSize(for: screen)
        let targetFrame = ALPanelSizingPolicy.steppedFrame(
            from: panel.frame,
            direction: direction,
            visibleFrame: screen?.visibleFrame
        )
        guard targetFrame != panel.frame else { return }
        panel.setFrame(targetFrame, display: true, animate: true)
        panel.invalidateShadow()
        UserDefaults.standard.set(NSStringFromRect(targetFrame), forKey: Self.savedFrameKey)
    }

    private func center(_ panel: ALPanel, on screen: NSScreen) {
        let origin = centeredOrigin(for: panel.frame.size, in: screen.visibleFrame)
        if panel.frame.origin != origin {
            panel.setFrameOrigin(origin)
        }
    }

    private func centeredOrigin(for size: NSSize, in frame: NSRect) -> NSPoint {
        // Center horizontally and bias upward, similar to Spotlight.
        NSPoint(
            x: frame.minX + (frame.width - size.width) / 2,
            y: frame.minY + frame.height * 0.66 - size.height / 2
        )
    }

    /// Present the folder chooser for the launcher's run directory. Guards
    /// `isPresentingDialog` so the panel doesn't auto-hide while the modal is up,
    /// and restores key focus afterward.
    ///
    /// The launcher panel is a `.nonactivatingPanel`, so Adeck is normally not
    /// the active app — the terminal that invoked the launcher stays frontmost. A
    /// modeless `openPanel.begin {}` has no owner window, so macOS attaches it to
    /// whatever app is frontmost (the terminal), which is why the picker used to
    /// pop up "inside Terminal". Instead we activate Adeck and run the panel
    /// app-modally (`runModal`) so it appears as our own standalone, centered
    /// window. Focus is handed back to the launcher when the picker closes.
    private func presentDirectoryPicker() {
        guard let panel else { return }
        isPresentingDialog = true
        let openPanel = NSOpenPanel()
        openPanel.canChooseDirectories = true
        openPanel.canChooseFiles = false
        openPanel.allowsMultipleSelection = false
        openPanel.prompt = String(localized: "Choose", comment: "AgenticLauncher folder picker confirm button")
        openPanel.message = String(
            localized: "Choose a working directory for this command or AI task",
            comment: "AgenticLauncher folder picker message"
        )
        if let cwd = ALWorkspace.current() {
            openPanel.directoryURL = URL(fileURLWithPath: cwd)
        }
        // Keep the picker above the launcher panel's current level so it never
        // slips behind the panel (including when pinned on top).
        openPanel.level = ALPinWindowPolicy.directoryPickerLevel(for: panel.level)
        // Bring Adeck forward so the modal panel is ours, not the terminal's.
        NSApp.activate(ignoringOtherApps: true)
        let response = openPanel.runModal()
        if response == .OK, let url = openPanel.url {
            viewModel.setRunDirectory(url.path)
        }
        isPresentingDialog = false
        // Return key focus to the launcher so typing / shortcuts resume.
        syncPanelPinState(on: panel)
        panel.makeKeyAndOrderFront(nil)
    }

    // MARK: - Launcher terminal

    private func runLauncherCommand(_ notification: Notification) {
        guard let raw = notification.userInfo?["text"] as? String else { return }
        let command = ALCommandText.normalized(raw)
        guard !command.isEmpty else { return }

        let requestedCwd = (notification.userInfo?["cwd"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cwd = validatedDirectory(requestedCwd)

        if surfaceTree.isEmpty {
            createLauncherTab(initialCommand: command, cwd: cwd)
            return
        }

        syncSelectedLauncherTab()
        if let selectedIndex = launcherTabs.firstIndex(where: { $0.id == selectedLauncherTabID }) {
            // Prefer the selected terminal, then scan the remaining tabs in visual
            // order. A semantic shell prompt and matching cwd are both required.
            for offset in 0..<launcherTabs.count {
                let index = (selectedIndex + offset) % launcherTabs.count
                let tab = launcherTabs[index]
                guard launcherTabCanRunCommand(tab, cwd: cwd) else { continue }
                selectLauncherTab(tab.id)
                reserveLauncherTab(tab.id)
                showLauncherTerminal()
                focusedSurface?.surfaceModel?.sendText(command)
                focusedSurface?.surfaceModel?.sendKeyEvent(.init(key: .enter))
                return
            }
        }

        createLauncherTab(initialCommand: command, cwd: cwd)
    }

    private func validatedDirectory(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        return path
    }

    private func normalizedDirectory(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }

    private func focusedSurface(in tab: LauncherTab) -> Ghostty.SurfaceView? {
        tab.surfaceTree.first { $0.id == tab.focusedSurfaceID } ?? tab.surfaceTree.first
    }

    private func launcherTabCanRunCommand(_ tab: LauncherTab, cwd: String?) -> Bool {
        guard ProcessInfo.processInfo.systemUptime >= tab.reservationDeadline,
              let surface = focusedSurface(in: tab),
              !surface.processExited,
              let model = surface.surfaceModel,
              model.isAtEmptyPrompt,
              !model.mouseCaptured else { return false }
        guard let cwd else { return true }
        return normalizedDirectory(surface.effectivePwd) == normalizedDirectory(cwd)
    }

    private func makeLauncherSurface(
        initialCommand: String? = nil,
        cwd: String? = nil
    ) -> (SplitTree<Ghostty.SurfaceView>, Ghostty.SurfaceView)? {
        guard let app = ghostty.app else { return nil }
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = cwd
        config.environmentVariables["GHOSTTY_AGENTIC_LAUNCHER"] = "1"
        if let initialCommand { config.initialInput = initialCommand + "\n" }
        let surface = Ghostty.SurfaceView(app, baseConfig: config)
        return (SplitTree(view: surface), surface)
    }

    private func syncSelectedLauncherTab() {
        ensureLauncherTabRegistered()
        guard let index = launcherTabs.firstIndex(where: { $0.id == selectedLauncherTabID }) else { return }
        launcherTabs[index].surfaceTree = surfaceTree
        launcherTabs[index].focusedSurfaceID = focusedSurface?.id
    }

    private func ensureLauncherTabRegistered() {
        guard launcherTabs.isEmpty, !surfaceTree.isEmpty else { return }
        let id = UUID()
        launcherTabs = [LauncherTab(
            id: id,
            surfaceTree: surfaceTree,
            focusedSurfaceID: focusedSurface?.id,
            reservationDeadline: 0
        )]
        selectedLauncherTabID = id
    }

    private func reserveLauncherTab(_ id: UUID) {
        guard let index = launcherTabs.firstIndex(where: { $0.id == id }) else { return }
        launcherTabs[index].reservationDeadline = ProcessInfo.processInfo.systemUptime + 1
    }

    private func createLauncherTab(initialCommand: String? = nil, cwd: String? = nil) {
        syncSelectedLauncherTab()
        guard let (tree, surface) = makeLauncherSurface(
            initialCommand: initialCommand,
            cwd: cwd
        ) else { return }
        let id = UUID()
        launcherTabs.append(LauncherTab(
            id: id,
            surfaceTree: tree,
            focusedSurfaceID: surface.id,
            reservationDeadline: initialCommand == nil ? 0 : ProcessInfo.processInfo.systemUptime + 1
        ))
        selectedLauncherTabID = id
        undoManager?.removeAllActions(withTarget: self)
        surfaceTree = tree
        focusedSurface = surface
        showLauncherTerminal()
        focusLauncherSurface(surface)
    }

    fileprivate func newLauncherTab() {
        createLauncherTab(cwd: validatedDirectory(viewModel.effectiveCwd))
    }

    @IBAction func newTab(_ sender: Any?) {
        guard showingTerminal, hasLauncherTerminal else {
            (NSApp.delegate as? AppDelegate)?.newTab(sender)
            return
        }
        newLauncherTab()
    }

    private func handleLauncherNewTab(_ notification: Notification) {
        guard showingTerminal,
              let surface = notification.object as? Ghostty.SurfaceView,
              surfaceTree.contains(surface)
        else { return }
        newLauncherTab()
    }

    func handleGotoTab(
        from surface: Ghostty.SurfaceView,
        tab: ghostty_action_goto_tab_e
    ) -> Bool {
        guard showingTerminal,
              let panel,
              TerminalShortcutFocusPolicy.canHandle(
                isKeyWindow: panel.isKeyWindow,
                targetBelongsToWindow: surface.window === panel,
                targetIsFirstResponder: surface.isFirstResponder
              ),
              launcherTabs.count > 1,
              let selectedIndex = launcherTabs.firstIndex(where: {
                $0.id == selectedLauncherTabID
              }),
              let destination = TerminalTabNavigation.destinationIndex(
                requested: tab.rawValue,
                selectedIndex: selectedIndex,
                count: launcherTabs.count
              ) else { return false }
        selectLauncherTab(launcherTabs[destination].id)
        return true
    }

    fileprivate func launcherTabShortcutHint(at index: Int) -> String? {
        guard launcherTabs.indices.contains(index) else { return nil }
        if let shortcut = ghostty.config.keyboardShortcut(
            for: "goto_tab:\(index + 1)"
        ) {
            return "\(shortcut)"
        }
        guard index == launcherTabs.count - 1,
              let shortcut = ghostty.config.keyboardShortcut(for: "last_tab") else {
            return nil
        }
        return "\(shortcut)"
    }

    fileprivate var launcherPanelIsKey: Bool {
        panel?.isKeyWindow == true
    }

    fileprivate func selectLauncherTab(_ id: UUID) {
        guard let index = launcherTabs.firstIndex(where: { $0.id == id }) else { return }
        if id != selectedLauncherTabID {
            syncSelectedLauncherTab()
            let tab = launcherTabs[index]
            selectedLauncherTabID = id
            undoManager?.removeAllActions(withTarget: self)
            surfaceTree = tab.surfaceTree
            focusedSurface = focusedSurface(in: tab)
        }
        if let surface = focusedSurface { focusLauncherSurface(surface) }
    }

    fileprivate func closeLauncherTab(_ id: UUID) {
        guard let index = launcherTabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = launcherTabs[index]
        let needsConfirm = tab.surfaceTree.contains(where: { $0.needsConfirmQuit })
        if id == selectedLauncherTabID || needsConfirm {
            if id != selectedLauncherTabID {
                selectLauncherTab(id)
            }
            if let root = surfaceTree.root {
                closeSurface(root, withConfirmation: needsConfirm)
            }
            return
        }
        launcherTabs.remove(at: index)
    }

    fileprivate var hasLauncherTerminal: Bool {
        !launcherTabs.isEmpty || !surfaceTree.isEmpty
    }

    fileprivate func showLauncherTerminal() {
        ensureLauncherTabRegistered()
        showingTerminal = true
        if panel?.isVisible != true { show() }
        let surface = focusedSurface.flatMap { surfaceTree.contains($0) ? $0 : nil }
            ?? surfaceTree.first
        guard let surface else { return }
        focusedSurface = surface
        focusLauncherSurface(surface)
    }

    fileprivate func showLauncherSearch() {
        syncSelectedLauncherTab()
        showingTerminal = false
        focusSearchField()
    }

    fileprivate func hideLauncher() {
        hide()
    }

    fileprivate func toggleLauncherTerminalPin() {
        isLauncherTerminalPinned.toggle()
        if isLauncherTerminalPinned, let panel, panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    fileprivate func toggleLauncherTerminalTabRail() {
        isLauncherTerminalTabRailCollapsed.toggle()
        if let surface = focusedSurface {
            focusLauncherSurface(surface)
        }
    }

    private func syncPanelPinState(on targetPanel: ALPanel? = nil) {
        guard let targetPanel = targetPanel ?? panel else { return }
        let desiredLevel = ALPinWindowPolicy.panelLevel(
            showingTerminal: showingTerminal,
            isTerminalPinnedOnTop: isLauncherTerminalPinned
        )
        if targetPanel.level != desiredLevel {
            targetPanel.level = desiredLevel
        }
    }

    private func focusLauncherSurface(_ surface: Ghostty.SurfaceView) {
        DispatchQueue.main.async { [weak self, weak surface] in
            guard let self, let surface, self.showingTerminal,
                  self.surfaceTree.contains(surface) else { return }
            Ghostty.moveFocus(to: surface)
            self.syncFocusToSurfaceTree()
        }
    }

    fileprivate func moveLauncherTerminalToNewWindow() {
        guard !isTransferringSurface, !surfaceTree.isEmpty,
              let selectedID = selectedLauncherTabID,
              launcherTabs.contains(where: { $0.id == selectedID }) else { return }
        isTransferringSurface = true
        syncSelectedLauncherTab()
        let tree = surfaceTree
        let transferredFocus = focusedSurface.flatMap { tree.contains($0) ? $0 : nil }
            ?? tree.first

        // Stop rendering before handing ownership of the selected PTY tree to a
        // normal window. Other launcher tabs remain retained in this controller.
        showingTerminal = false
        hide(restoringPreviousApp: false)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.undoManager?.removeAllActions(withTarget: self)
            self.launcherTabs.removeAll { $0.id == selectedID }
            if let replacement = self.launcherTabs.indices.first {
                let tab = self.launcherTabs[replacement]
                self.selectedLauncherTabID = tab.id
                self.surfaceTree = tab.surfaceTree
                self.focusedSurface = self.focusedSurface(in: tab)
            } else {
                self.selectedLauncherTabID = nil
                self.surfaceTree = .init()
                self.focusedSurface = nil
            }
            let destination = TerminalController.newWindow(
                self.ghostty,
                tree: tree,
                confirmUndo: false
            )
            destination.undoManager?.removeAllActions(withTarget: destination)
            NSApp.activate(ignoringOtherApps: true)
            destination.window?.makeKeyAndOrderFront(nil)
            if let transferredFocus {
                destination.focusedSurface = transferredFocus
                destination.focusSurface(transferredFocus)
            }
            self.isTransferringSurface = false
        }
    }

    fileprivate func openInAdeckDaemon(conversationID: String?) {
        let resolvedID = conversationID.map { AdeckDaemonStore.shared.resolvedConversationID(for: $0) }
        hide(restoringPreviousApp: false)
        AdeckDaemonWindowController.shared(ghostty).present(conversationID: resolvedID)
    }

    // MARK: - Key handling

    private func shouldReturnToSearchOnEscape(_ event: NSEvent) -> Bool {
        guard showingTerminal,
              let panel,
              panel.isKeyWindow,
              panel.attachedSheet == nil
        else { return false }
        guard let surface = focusedSurface.flatMap({ surfaceTree.contains($0) ? $0 : nil })
                ?? surfaceTree.first else {
            return true
        }
        guard let model = surface.surfaceModel else { return surface.processExited }
        var ghosttyEvent = event.ghosttyKeyEvent(GHOSTTY_ACTION_PRESS)
        let bindingFlags: Ghostty.Input.BindingFlags? = (event.characters ?? "").withCString { ptr in
            ghosttyEvent.text = ptr
            return model.keyIsBinding(ghosttyEvent)
        }
        let hasKeyBinding = ALEscapeFallbackPolicy.hasBlockingKeyBinding(bindingFlags)
        let hasPendingInputState = surface.hasMarkedText()
            || !surface.keySequence.isEmpty
            || !surface.keyTables.isEmpty
            || surface.searchState != nil
        let foregroundProcesses: [Ghostty.Surface.ProcessIdentity] = {
            guard let fgPID = model.foregroundPID, fgPID > 0 else { return [] }
            return Ghostty.Surface.processIdentitiesByGroup([fgPID])[fgPID] ?? []
        }()
        return ALEscapeFallbackPolicy.shouldReturn(
            foregroundProcesses: foregroundProcesses,
            fallbackExecutablePath: model.foregroundExecutablePath,
            mouseCaptured: model.mouseCaptured,
            processExited: surface.processExited,
            hasKeyBinding: hasKeyBinding,
            hasPendingInputState: hasPendingInputState
        )
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let panel = self.panel, panel.isKeyWindow else { return event }
            // Keep terminal Escape input intact whenever a foreground program is running,
            // mouse tracking is active, IME is composing, or a Ghostty keybind matches.
            // When the terminal is idle (no foreground program) or exited, consume plain
            // Escape and return to Launcher search without forwarding ESC (0x1B) to the
            // PTY (which in zsh/bash emacs mode would latch as a Meta prefix and corrupt
            // the next bracketed paste into literal `[200~...~`).
            if self.showingTerminal {
                let termFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                // Cmd+Shift+A captures current launcher terminal output and asks AdeckDaemon.
                if termFlags == [.command, .shift], event.keyCode == 0 { // A
                    self.askAdeckDaemonFromLauncherTerminal()
                    return nil
                }
                if !event.isARepeat,
                   EscapeClosableWindow.shouldDismiss(for: event),
                   self.shouldReturnToSearchOnEscape(event) {
                    self.showLauncherSearch()
                    return nil
                }
                return event
            }
            // Standard edit shortcuts (Copy / Paste / Cut / Select All / Undo / Redo).
            // This is a borderless, non-activating panel with no Edit menu, so route
            // them through the panel's responder chain ourselves. When the search field
            // has no selected text, Cmd+C copies the selected launcher item instead.
            let dismissesWithEscape = EscapeClosableWindow.shouldDismiss(for: event)
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == .command,
               event.keyCode == 8, // C
               self.viewModel.activeConversationID == nil,
               !self.viewModel.isCreatingSnippet,
               !self.viewModel.actionPanelPresented {
                let hasTextSelection: Bool = {
                    if let textView = panel.firstResponder as? NSTextView {
                        return textView.selectedRange().length > 0
                    }
                    if let textField = panel.firstResponder as? NSTextField,
                       let editor = textField.currentEditor() {
                        return editor.selectedRange.length > 0
                    }
                    if let responder = panel.firstResponder,
                       responder !== panel,
                       !(responder is NSWindow),
                       responder.responds(to: #selector(NSText.copy(_:))) {
                        return true
                    }
                    return false
                }()
                if !hasTextSelection, self.viewModel.copySelectedItem() {
                    return nil
                }
            }
            if StandardTextEditingShortcuts.route(event, in: self.panel) {
                return nil
            }
            // Do not hijack Return, Tab, arrows, or Escape while an IME is
            // actively composing marked text (e.g. Chinese/Japanese input).
            if (panel.firstResponder as? NSTextView)?.hasMarkedText() == true {
                return event
            }
            // Escape dismisses the deepest launcher layer first, then the panel.
            if dismissesWithEscape {
                if self.viewModel.actionPanelPresented {
                    self.viewModel.actionPanelPresented = false
                    self.viewModel.actionPanelFilter = ""
                    self.viewModel.actionPanelSelectedIndex = 0
                    self.focusSearchField()
                } else if self.viewModel.directoryMenuPresented {
                    self.viewModel.directoryMenuPresented = false
                } else if self.viewModel.pendingQuicklink != nil {
                    self.viewModel.cancelPendingQuicklink()
                } else if self.viewModel.isCreatingSnippet {
                    self.viewModel.cancelSnippetCreation()
                } else if self.viewModel.activeConversationID != nil {
                    self.viewModel.activeConversationID = nil
                } else if self.viewModel.page == .fileSearch && self.viewModel.isLoadingResults {
                    self.viewModel.stopFileSearch()
                } else if self.viewModel.isSubPage {
                    self.viewModel.closePage()
                } else {
                    self.hide()
                }
                return nil
            }
            // Proportional panel scaling shortcuts: Cmd+= / Cmd++ grow, Cmd+- shrink, Cmd+0 reset.
            if flags == .command || flags == [.command, .shift] {
                switch event.keyCode {
                case 24, 69: // = / + / Numpad +
                    self.stepPanelScale(direction: 1)
                    return nil
                case 27, 78 where flags == .command: // - / Numpad -
                    self.stepPanelScale(direction: -1)
                    return nil
                case 29, 82 where flags == .command: // 0 / Numpad 0
                    self.stepPanelScale(direction: 0)
                    return nil
                default:
                    break
                }
            }
            // Editors own Return and typing while a detail surface is active.
            if self.viewModel.activeConversationID != nil {
                if CommandEnterShortcut.matches(event), panel.performKeyEquivalent(with: event) {
                    return nil
                }
                return event
            }
            if self.viewModel.isCreatingSnippet {
                return event
            }
            // Action Panel keyboard handling when open.
            if self.viewModel.actionPanelPresented {
                if flags == .command, event.keyCode == 40 { // Cmd+K closes Action Panel
                    self.viewModel.actionPanelPresented = false
                    self.viewModel.actionPanelFilter = ""
                    self.focusSearchField()
                    return nil
                }
                if let item = self.viewModel.selectedItem {
                    let allActions = ALQuickActionsBuilder.actions(
                        for: item,
                        vm: self.viewModel,
                        onOpenInAdeckDaemon: { [weak self] id in self?.openInAdeckDaemon(conversationID: id) },
                        onDismiss: { [weak self] in self?.hide() }
                    )
                    let filtered = ALActionPanelView.filterActions(allActions, query: self.viewModel.actionPanelFilter)
                    switch event.keyCode {
                    case 125: // Down
                        if !filtered.isEmpty {
                            self.viewModel.actionPanelSelectedIndex = min(filtered.count - 1, self.viewModel.actionPanelSelectedIndex + 1)
                        }
                        return nil
                    case 126: // Up
                        if !filtered.isEmpty {
                            self.viewModel.actionPanelSelectedIndex = max(0, self.viewModel.actionPanelSelectedIndex - 1)
                        }
                        return nil
                    case 36, 76: // Return
                        if filtered.indices.contains(self.viewModel.actionPanelSelectedIndex) {
                            let action = filtered[self.viewModel.actionPanelSelectedIndex]
                            self.viewModel.actionPanelPresented = false
                            self.viewModel.actionPanelFilter = ""
                            if case .executed = action.perform() {
                                self.hide()
                            } else {
                                self.focusSearchField()
                            }
                        }
                        return nil
                    default:
                        break
                    }
                }
                return event
            }
            // Working Directory popover keyboard handling when open.
            if self.viewModel.directoryMenuPresented {
                if flags == .command, event.keyCode == 2 { // Cmd+D toggles closed
                    self.viewModel.directoryMenuPresented = false
                    return nil
                }
                let recents = Array(self.viewModel.recentRunDirectories.prefix(5))
                let totalRows = recents.count + 1
                switch event.keyCode {
                case 125: // Down
                    self.viewModel.directoryMenuSelectedIndex = min(totalRows - 1, self.viewModel.directoryMenuSelectedIndex + 1)
                    return nil
                case 126: // Up
                    self.viewModel.directoryMenuSelectedIndex = max(0, self.viewModel.directoryMenuSelectedIndex - 1)
                    return nil
                case 36, 76: // Return
                    let idx = self.viewModel.directoryMenuSelectedIndex
                    if idx < recents.count {
                        self.viewModel.setRunDirectory(recents[idx])
                    } else {
                        self.viewModel.chooseRunDirectory()
                    }
                    return nil
                default:
                    return event
                }
            }
            // Inline Quicklink argument submission.
            if self.viewModel.pendingQuicklink != nil, event.keyCode == 36 || event.keyCode == 76 {
                if case .executed = self.viewModel.submitPendingQuicklinkArgument() {
                    self.hide()
                }
                return nil
            }
            // Global launcher command shortcuts.
            if flags == .command {
                switch event.keyCode {
                case 40: // Cmd+K opens searchable Action Panel
                    if self.viewModel.selectedItem != nil {
                        self.viewModel.directoryMenuPresented = false
                        self.viewModel.actionPanelFilter = ""
                        self.viewModel.actionPanelSelectedIndex = 0
                        self.viewModel.actionPanelPresented = true
                        return nil
                    }
                case 2: // Cmd+D toggles Working Directory popover
                    if !self.viewModel.isSubPage {
                        self.viewModel.actionPanelPresented = false
                        self.viewModel.directoryMenuSelectedIndex = 0
                        self.viewModel.directoryMenuPresented.toggle()
                        return nil
                    }
                case 46: // Cmd+M opens Ask AI engine & model picker
                    if self.viewModel.page == .root {
                        self.viewModel.openAskAIOptions()
                        return nil
                    }
                case 15: // Cmd+R explicitly refreshes current launcher results
                    self.viewModel.forceRefresh()
                    return nil
                case 51: // Cmd+Backspace deletes selected record
                    if let item = self.viewModel.selectedItem {
                        switch item.kind {
                        case .clipboard:
                            self.viewModel.deleteClipboardItem(item)
                            return nil
                        case .snippet:
                            self.viewModel.deleteSnippet(itemID: item.id)
                            return nil
                        case .quicklink:
                            self.viewModel.deleteQuicklink(id: item.payload)
                            return nil
                        case .customCommand:
                            self.viewModel.deleteCustomCommand(id: item.payload)
                            return nil
                        case .note:
                            self.viewModel.deleteNote(path: item.payload)
                            return nil
                        default:
                            break
                        }
                    }
                case 36, 76: // Cmd+Return on AdeckDaemon row or unified session row
                    if let item = self.viewModel.selectedItem {
                        if item.kind == .agentPrompt {
                            _ = self.viewModel.synthesizeShellCommand(item.payload)
                            return nil
                        }
                        if item.kind == .unifiedSession,
                           let unified = self.viewModel.unifiedSessionItem(for: item.id) {
                            self.viewModel.performUnifiedSessionSecondaryAction(unified)
                            self.hide()
                            return nil
                        }
                    }
                case 18, 19, 20, 21, 23, 22, 26, 28, 25: // Cmd+1..9 quick-run
                    let digitMap: [UInt16: Int] = [
                        18: 0, 19: 1, 20: 2, 21: 3, 23: 4, 22: 5, 26: 6, 28: 7, 25: 8,
                    ]
                    if let index = digitMap[event.keyCode] {
                        switch self.viewModel.executeItemAtIndex(index) {
                        case .executed:
                            self.hide()
                            return nil
                        case .inserted:
                            return nil
                        case .none:
                            break
                        }
                    }
                default:
                    break
                }
            }
            // Shift+Return on Clipboard item pastes plain text.
            if flags == .shift, event.keyCode == 36 || event.keyCode == 76,
               let item = self.viewModel.selectedItem, item.kind == .clipboard {
                if case .executed = self.viewModel.pasteClipboardPlainText(item) {
                    self.hide()
                }
                return nil
            }
            // Calculator shortcuts: ⇧⌘C copies Q&A, ⇧⌘H opens history, and ⇧⌘↩ fills the search field.
            if let item = self.viewModel.selectedItem,
               item.kind == .calculator {
                if flags == [.command, .shift] {
                    switch event.keyCode {
                    case 8: // C
                        _ = self.viewModel.copyCalculatorQuestionAndAnswer()
                        return nil
                    case 4: // H
                        self.viewModel.openCalculatorHistory()
                        return nil
                    case 36, 76: // Return
                        self.viewModel.putCalculatorAnswerInSearchBar()
                        return nil
                    default:
                        break
                    }
                }
            }
            // Emacs/Vim-style Ctrl+N/P/J/K navigation alongside arrow keys.
            if flags == .control {
                switch event.keyCode {
                case 45, 38: // N, J
                    self.viewModel.moveSelection(1)
                    return nil
                case 35, 40: // P, K
                    self.viewModel.moveSelection(-1)
                    return nil
                default:
                    break
                }
            }
            switch event.keyCode {
            case 36, 76: // Return, Numpad Return
                ALVoiceDictation.shared.stop()
        if viewModel.page == .fileSearch && viewModel.isLoadingResults {
            viewModel.stopFileSearch()
        }
                switch self.viewModel.performPrimaryAction() {
                case .executed:
                    self.hide()
                    return nil
                case .inserted:
                    return nil
                case .none:
                    return event
                }
            case 48: // Tab cycles scope in Sessions & Bots, inserts a skill/mention, accepts a candidate, or opens detail.
                if self.viewModel.page == .conversations {
                    self.viewModel.cycleUnifiedSessionScope(reverse: flags.contains(.shift))
                    return nil
                }
                if let item = self.viewModel.selectedItem,
                   item.kind == .skill || item.kind == .contextMention {
                    _ = self.viewModel.performPrimaryAction()
                    return nil
                }
                if self.viewModel.acceptSelectedCommandCandidate() {
                    return nil
                }
                if self.viewModel.openSelectedDetail() {
                    return nil
                }
                return event
            case 125: // Down
                self.viewModel.moveSelection(1)
                return nil
            case 126: // Up
                self.viewModel.moveSelection(-1)
                return nil
            case 115: // Home
                self.viewModel.moveSelectionToStart()
                return nil
            case 119: // End
                self.viewModel.moveSelectionToEnd()
                return nil
            case 116: // PageUp
                self.viewModel.moveSelectionPage(-1)
                return nil
            case 121: // PageDown
                self.viewModel.moveSelectionPage(1)
                return nil
            default:
                return event
            }
        }
    }

    func askAdeckDaemonFromLauncherTerminal() {
        let surfaceID = focusedSurface?.id.uuidString
        let cwd = focusedSurface?.effectivePwd ?? viewModel.effectiveCwd
        showLauncherSearch()
        _ = viewModel.askAdeckDaemonAboutTerminal(surfaceID: surfaceID, cwd: cwd)
    }

    private func removeKeyMonitor() {
        if let m = keyMonitor {
            NSEvent.removeMonitor(m)
            keyMonitor = nil
        }
    }
}

/// AgenticLauncher main view: grouped results with a bottom action bar.
private struct ALSearchView: View {
    @ObservedObject var vm: ALViewModel
    let hasTerminal: Bool
    let onOpenTerminal: () -> Void
    let onOpenInAdeckDaemon: (String?) -> Void
    let onSearchFieldReady: (NSTextField) -> Void
    let onDismiss: () -> Void
    /// Last single-tap (item id + timestamp), used to detect a double-click
    /// manually. Attaching both `.onTapGesture(count: 2)` and a single-tap
    /// gesture forces SwiftUI to wait out the double-click interval before it
    /// can confirm a single tap, which makes click-to-select feel laggy. We
    /// select immediately on every tap and treat a second tap on the same row
    /// within the system double-click interval as "execute".
    @State private var lastTap: (id: ALItem.ID, at: Date)?
    @StateObject private var commandKeyMonitor = CommandKeyMonitor()
    @ObservedObject private var dictation = ALVoiceDictation.shared
    @AppStorage(QPKeys.featureSlashSkills) private var slashSkillsEnabled = false

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            VStack(spacing: 0) {
                searchField
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(ALVisualStyle.raised)
                    .alWindowDragRegion()
                if vm.activeClipboardHistory {
                    clipboardFilterBar
                } else if vm.page == .conversations {
                    unifiedSessionScopeBar
                } else if vm.page == .fileSearch && vm.isLoadingResults {
                    fileSearchStatusBar
                } else if shouldShowContextChips {
                    ambientContextChipsBar
                }
                Rectangle()
                    .fill(ALVisualStyle.hairline)
                    .frame(height: 1)
                resultsList
                Rectangle()
                    .fill(ALVisualStyle.hairline)
                    .frame(height: 1)
                bottomBar
            }

            if vm.directoryMenuPresented {
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture { vm.directoryMenuPresented = false }
                    .transition(.opacity)

                ALDirectoryMenu(vm: vm)
                    .padding(.leading, 16)
                    .padding(.bottom, 52)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottomLeading)))
                    .zIndex(1)
            }

            if vm.actionPanelPresented, let item = vm.selectedItem {
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        vm.actionPanelPresented = false
                        vm.actionPanelFilter = ""
                    }
                    .transition(.opacity)

                HStack {
                    Spacer()
                    ALActionPanelView(
                        itemTitle: item.title,
                        actions: ALQuickActionsBuilder.actions(
                            for: item,
                            vm: vm,
                            onOpenInAdeckDaemon: onOpenInAdeckDaemon,
                            onDismiss: onDismiss
                        ),
                        filter: $vm.actionPanelFilter,
                        selectedIndex: $vm.actionPanelSelectedIndex,
                        onExecute: { action in
                            vm.actionPanelPresented = false
                            vm.actionPanelFilter = ""
                            if case .executed = action.perform() { onDismiss() }
                        },
                        onDismiss: {
                            vm.actionPanelPresented = false
                            vm.actionPanelFilter = ""
                        }
                    )
                    .padding(.trailing, 14)
                    .padding(.bottom, 50)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottomTrailing)))
                .zIndex(2)
            }
        }
        .background(Color.clear)
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: vm.directoryMenuPresented)
        .animation(.spring(response: 0.2, dampingFraction: 0.88), value: vm.actionPanelPresented)
        .onAppear { commandKeyMonitor.start() }
        .onDisappear { commandKeyMonitor.stop() }
    }

    private var availableContextChips: [ALContextAttachment] {
        vm.availableContextAttachments
    }

    private var shouldShowContextChips: Bool {
        vm.page == .root
            && vm.pendingQuicklink == nil
            && !availableContextChips.isEmpty
            && (vm.selectedItem?.kind == .agentPrompt || vm.mode == .ai || vm.mode == .mention)
    }

    private var ambientContextChipsBar: some View {
        HStack(spacing: 6) {
            Text(String(localized: "Context:"))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.tertiary)
            ForEach(availableContextChips) { attachment in
                let active = vm.attachedContexts.contains(attachment)
                let isAgentSessionChip = attachment == .terminal && vm.ambientContext?.activeAgentSession != nil
                Button {
                    vm.toggleContextAttachment(attachment)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: active ? "checkmark.circle.fill" : vm.contextAttachmentIcon(for: attachment))
                            .font(.system(size: 10, weight: .semibold))
                        Text(vm.contextAttachmentLabel(for: attachment))
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: isAgentSessionChip ? 240 : nil, alignment: .leading)
                    .foregroundStyle(active ? ALVisualStyle.accent : Color.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        active ? ALVisualStyle.accent.opacity(0.14) : Color.primary.opacity(0.05),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .help(vm.contextAttachmentTooltip(for: attachment))
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 7)
        .background(ALVisualStyle.raised)
        .alWindowDragRegion()
    }

    private var fileSearchStatusBar: some View {
        let foundCount = vm.sections.reduce(0) { $0 + $1.items.count }
        return HStack(spacing: 8) {
            ProgressView()
                .controlSize(.mini)
            if foundCount > 0 {
                Text(
                    String(
                        format: String(localized: "Searching more files… (%lld found)"),
                        Int64(foundCount)
                    )
                )
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            } else {
                Text(String(localized: "Searching files…"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                vm.stopFileSearch()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 8.5, weight: .semibold))
                    Text(String(localized: "Stop"))
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(AdeckHighlight.foreground)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    AdeckHighlight.accent.opacity(0.14),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .help(
                ShortcutTooltipFormatter.tooltip(
                    String(localized: "Stop file search"),
                    shortcut: "Esc"
                )
            )
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 7)
        .background(ALVisualStyle.raised)
        .alWindowDragRegion()
    }

    private var unifiedSessionScopeBar: some View {
        let counts = vm.unifiedSessionBucketCounts
        return VStack(alignment: .leading, spacing: 4) {
            UnifiedSessionScopeBar(
                scope: $vm.unifiedSessionScope,
                totalCount: counts.total,
                runningCount: counts.running,
                botCount: counts.bot,
                historyCount: counts.history
            )
            if let error = vm.unifiedSessionSearchError {
                Text(error)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 7)
        .background(ALVisualStyle.raised)
        .alWindowDragRegion()
    }

    private var clipboardFilterBar: some View {
        HStack(spacing: 6) {
            ForEach(ALClipboardFilter.allCases) { filter in
                let active = vm.clipboardFilter == filter
                Button {
                    vm.clipboardFilter = filter
                } label: {
                    Text(filter.label)
                        .font(.system(size: 11, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? ALVisualStyle.accent : Color.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(
                            active ? ALVisualStyle.accent.opacity(0.14) : Color.primary.opacity(0.05),
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
            }
            Spacer()
            Button {
                vm.clearAllClipboardHistory()
            } label: {
                Label(String(localized: "Clear All"), systemImage: "trash")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 7)
        .background(ALVisualStyle.raised)
        .alWindowDragRegion()
    }

    private var isSubPage: Bool { vm.isSubPage }

    private var searchField: some View {
        HStack(spacing: 10) {
            if let pending = vm.pendingQuicklink {
                HStack(spacing: 6) {
                    Image(systemName: "link")
                        .font(.system(size: 11, weight: .semibold))
                    Text(pending.name)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Button {
                        vm.cancelPendingQuicklink()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .buttonStyle(.plain)
                }
                .foregroundStyle(ALVisualStyle.accent)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(ALVisualStyle.accent.opacity(0.14), in: Capsule())
            } else if isSubPage {
                Button {
                    vm.closePage()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 14, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(ShortcutTooltipFormatter.tooltip(String(localized: "Back to search"), shortcut: "Esc"))
            } else {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 15, weight: .medium))
                    .allowsHitTesting(false)
            }

            ALSearchField(
                text: $vm.query,
                placeholder: placeholder,
                onReady: onSearchFieldReady
            )
            .frame(height: 24)
            .clipped()

            if !vm.query.isEmpty {
                Button {
                    vm.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Clear search"))
            }

            if !isSubPage && vm.pendingQuicklink == nil {
                Button {
                    dictation.toggle(
                        onText: { text in vm.query = text },
                        onError: { msg in
                            vm.showToast(message: msg, systemImage: "mic.slash")
                        }
                    )
                } label: {
                    Image(systemName: dictation.isListening ? "mic.fill" : "mic")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(dictation.isListening ? Color.red : Color.secondary)
                        .frame(width: 24, height: 22)
                        .background(
                            dictation.isListening ? Color.red.opacity(0.14) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .help(dictation.isListening
                      ? String(localized: "Stop dictation")
                      : String(localized: "Dictate prompt"))
            }

            if vm.page == .conversations {
                HStack(spacing: 2) {
                    AgentSearchOptionButton(
                        label: "Aa",
                        tooltip: "Match Case",
                        isEnabled: $vm.unifiedSessionSearchOptions.matchCase
                    )
                    AgentSearchOptionButton(
                        label: "ab",
                        tooltip: "Match Whole Word",
                        showsWholeWordBracket: true,
                        isEnabled: $vm.unifiedSessionSearchOptions.matchWholeWord
                    )
                    AgentSearchOptionButton(
                        label: ".*",
                        tooltip: "Use Regular Expression",
                        isEnabled: $vm.unifiedSessionSearchOptions.useRegularExpression
                    )
                }
            } else if isSubPage {
                Image(systemName: modeIcon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ALVisualStyle.accent)
                    .frame(width: 26, height: 22)
                    .background(
                        ALVisualStyle.accent.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .allowsHitTesting(false)
            }
        }
    }

    private var placeholder: String {
        if let pending = vm.pendingQuicklink {
            return String(format: String(localized: "Enter argument for %@…"), pending.name)
        }
        switch vm.page {
        case .clipboard: return String(localized: "Search clipboard history…")
        case .commandHistory: return String(localized: "Search command history…")
        case .conversations: return String(localized: "Search running agents, Bots, and sessions…")
        case .calculatorHistory: return String(localized: "Search calculator history…")
        case .fileSearch: return String(localized: "Search files and folders…")
        case .webSearch: return String(localized: "Search Google…")
        case .notes: return String(localized: "Search notes…")
        case .uninstall: return String(localized: "Filter apps to uninstall…")
        case .quicklinks: return String(localized: "Search quicklinks…")
        case .snippets: return String(localized: "Search snippets…")
        case .windowSwitcher: return String(localized: "Search open windows…")
        case .commandCandidates: return String(localized: "Filter command completions…")
        case .askAIOptions: return String(localized: "Filter agents, or type a model name…")
        case .root, .conversation:
            if slashSkillsEnabled {
                return String(localized: "Run a command, ask AI, / for skills, @ for context…")
            }
            return String(localized: "Run a command, ask AI, @ for context…")
        }
    }

    @ViewBuilder
    private var resultsList: some View {
        if usesPreviewPane {
            HSplitView {
                resultsScrollView
                    .frame(minWidth: 220, idealWidth: 280, maxWidth: 420)
                selectedItemDetail
                    .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            resultsScrollView
        }
    }

    private var usesPreviewPane: Bool {
        switch vm.page {
        case .clipboard, .commandHistory, .commandCandidates, .conversations, .fileSearch:
            return true
        default:
            return false
        }
    }

    private var flatItemIndexByID: [ALItem.ID: Int] {
        var map: [ALItem.ID: Int] = [:]
        var idx = 0
        for section in vm.sections {
            for item in section.items {
                map[item.id] = idx
                idx += 1
            }
        }
        return map
    }

    private var resultsScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(vm.sections) { section in
                        Text(section.title.uppercased())
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .tracking(0.5)
                            .foregroundStyle(Color.secondary.opacity(0.9))
                            .padding(.horizontal, 16)
                            .padding(.top, 10)
                        ForEach(section.items) { item in
                            if item.kind == .unifiedSession,
                               let unified = vm.unifiedSessionItem(for: item.id) {
                                UnifiedSessionCompactRowView(
                                    item: unified,
                                    searchPattern: vm.unifiedSessionActivePattern,
                                    hasQuery: !vm.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                    isSelected: item.id == vm.selectedID,
                                    onSelect: {
                                        vm.selectItem(id: item.id)
                                        let now = Date()
                                        if let last = lastTap, last.id == item.id,
                                           now.timeIntervalSince(last.at) <= NSEvent.doubleClickInterval {
                                            lastTap = nil
                                            vm.openUnifiedSession(unified, snippet: nil)
                                            onDismiss()
                                        } else {
                                            lastTap = (item.id, now)
                                        }
                                    },
                                    onDoubleTap: {
                                        lastTap = nil
                                        vm.openUnifiedSession(unified, snippet: nil)
                                        onDismiss()
                                    }
                                )
                                .id(item.id)
                                .contextMenu { actionsMenu(for: item) }
                            } else {
                                let rowIdx = flatItemIndexByID[item.id]
                                let quickShortcut: String? = (commandKeyMonitor.isCommandHeld && !vm.actionPanelPresented)
                                    ? rowIdx.flatMap { $0 < 9 ? "⌘\($0 + 1)" : nil }
                                    : nil
                                ALResultRow(
                                    item: item,
                                    selected: item.id == vm.selectedID,
                                    showsSubtitle: !usesPreviewPane,
                                    highlightQuery: vm.query,
                                    shortcutBadge: quickShortcut,
                                    selectedBotID: vm.selectedBotID,
                                    onSelectBot: { botID in
                                        vm.selectBot(botID)
                                    },
                                    onOpenAdeckDaemon: {
                                        onOpenInAdeckDaemon(nil)
                                    }
                                )
                                    .id(item.id)
                                    .contentShape(Rectangle())
                                    .help(item.kind == .directory && item.id != "dir-picker" ? item.payload : "")
                                    .onAppear {
                                        vm.loadMoreClipboardHistoryIfNeeded(currentItemID: item.id)
                                    }
                                    .onTapGesture {
                                        // Select immediately — no waiting on a
                                        // double-click gesture to disambiguate.
                                        vm.selectItem(id: item.id)
                                        // Live terminal & agent switcher rows have no
                                        // preview pane, so clicking one jumps straight
                                        // to that tab/surface.
                                        if item.kind == .liveTerminal {
                                            lastTap = nil
                                            if case .executed = vm.performPrimaryAction() { onDismiss() }
                                            return
                                        }
                                        let now = Date()
                                        if let last = lastTap, last.id == item.id,
                                           now.timeIntervalSince(last.at) <= NSEvent.doubleClickInterval {
                                            lastTap = nil
                                            if case .executed = vm.performPrimaryAction() { onDismiss() }
                                        } else {
                                            lastTap = (item.id, now)
                                        }
                                    }
                                    .contextMenu { actionsMenu(for: item) }
                            }
                        }
                    }
                    if vm.sections.isEmpty {
                        if vm.isLoadingResults {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(String(localized: "Searching…"))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 20)
                        } else {
                            Text(String(localized: "No results"))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 20)
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }
            .onChange(of: vm.selectedID) { _, newID in
                guard let newID else { return }
                withAnimation(.easeInOut(duration: 0.1)) {
                    proxy.scrollTo(newID)
                }
            }
        }
    }

    @ViewBuilder
    private var selectedItemDetail: some View {
        if let item = vm.selectedItem {
            switch item.kind {
            case .clipboard:
                ALClipboardPreview(item: item)
                    .id(item.id)
            case .command, .commandCompletion:
                ALTextPreview(text: item.payload, isMonospaced: true)
            case .unifiedSession:
                UnifiedSessionMatchPreviewPane(
                    item: vm.unifiedSessionItem(for: item.id),
                    searchPattern: vm.unifiedSessionActivePattern,
                    hasQuery: !vm.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    onOpenMatch: { unified, snippet in
                        vm.openUnifiedSession(unified, snippet: snippet)
                        onDismiss()
                    }
                )
            case .conversation:
                if !item.payload.isEmpty {
                    ALConversationPreview(
                        conversationID: item.payload,
                        onOpenInAdeckDaemon: { onOpenInAdeckDaemon(item.payload) }
                    )
                } else {
                    Color.clear
                }
            case .file:
                ALFilePreviewPane(
                    path: item.payload,
                    onOpen: {
                        NSWorkspace.shared.open(URL(fileURLWithPath: item.payload))
                        onDismiss()
                    },
                    onReveal: {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.payload)])
                        onDismiss()
                    },
                    onOpenInTerminal: {
                        var isDir: ObjCBool = false
                        let exists = FileManager.default.fileExists(atPath: item.payload, isDirectory: &isDir)
                        let folder = (exists && isDir.boolValue)
                            ? item.payload
                            : (item.payload as NSString).deletingLastPathComponent
                        let escaped = folder.replacingOccurrences(of: "'", with: "'\\''")
                        _ = vm.runCommandInLauncherTerminal("cd '\(escaped)' && ls", cwd: folder)
                    },
                    onCopyPath: {
                        QPPaster.copyText(item.payload)
                        vm.showCopiedToast()
                    },
                    onAskAdeckDaemon: {
                        _ = vm.startAdeckDaemonPrompt(String(localized: "Inspect and explain this file: ") + item.payload)
                    }
                )
                .id(item.id)
            default:
                Color.clear
            }
        } else {
            Color.clear
        }
    }

    /// Context actions reuse `ALQuickActionsBuilder` so right-click menus stay
    /// in complete parity with the `Cmd+K` Action Panel.
    @ViewBuilder
    private func actionsMenu(for item: ALItem) -> some View {
        let actions = ALQuickActionsBuilder.actions(
            for: item,
            vm: vm,
            onOpenInAdeckDaemon: onOpenInAdeckDaemon,
            onDismiss: onDismiss
        )
        ForEach(actions) { action in
            Button(role: action.isDestructive ? .destructive : nil) {
                if case .executed = action.perform() { onDismiss() }
            } label: {
                Label(action.title, systemImage: action.systemImage)
            }
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 8) {
            if !isSubPage {
                Button {
                    vm.directoryMenuPresented.toggle()
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(
                            vm.directoryMenuPresented ? ALVisualStyle.accent : Color.secondary
                        )
                        .frame(width: 20, height: 20)
                        .background(
                            vm.directoryMenuPresented
                                ? ALVisualStyle.accent.opacity(0.10)
                                : Color.primary.opacity(0.035),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .help(String(localized: "Working Directory"))

                Text(vm.effectiveCwdDisplay)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 380, alignment: .leading)
                    .layoutPriority(-1)
                    .help(vm.effectiveCwd)
            }
            Spacer()
            if hasTerminal {
                Button(action: onOpenTerminal) {
                    Label(String(localized: "Running Terminal"), systemImage: "terminal")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(ALVisualStyle.accent)
                .help(String(localized: "Show the running launcher terminal"))
            }
            if let item = vm.selectedItem {
                if item.kind == .skill || item.kind == .contextMention {
                    keyCapLabel(String(localized: "Insert"), key: "⇥")
                } else if item.kind == .commandCompletion {
                    keyCapLabel(String(localized: "Complete"), key: "⇥")
                } else if let label = detailLabel(for: item) {
                    keyCapLabel(label, key: "⇥")
                }
                keyCapLabel(actionLabel(for: item), key: "⏎")
                Button {
                    vm.directoryMenuPresented = false
                    vm.actionPanelFilter = ""
                    vm.actionPanelSelectedIndex = 0
                    vm.actionPanelPresented.toggle()
                } label: {
                    keyCapLabel(String(localized: "Actions"), key: "⌘K")
                }
                .buttonStyle(.plain)
                if item.kind == .calculator {
                    keyCapLabel(String(localized: "Copy Question and Answer"), key: "⇧⌘C")
                    if item.id == "calculator" {
                        keyCapLabel(String(localized: "History"), key: "⇧⌘H")
                    }
                }
            } else {
                Text(String(localized: "Type to search"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.clear)
    }

    private func keyCapLabel(_ label: String, key: String) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
            Text(key)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                )
        }
    }

    private var modeIcon: String {
        switch vm.mode {
        case .browse: return "magnifyingglass"
        case .command, .commandCandidates: return "terminal"
        case .ai: return "sparkles"
        case .skill: return "chevron.left.forwardslash.chevron.right"
        case .clipboard: return "doc.on.clipboard"
        case .commandHistory: return "clock.arrow.circlepath"
        case .conversations: return "bubble.left.and.bubble.right"
        case .calculator: return "equal.square"
        case .catalog: return "command"
        case .fileSearch: return "doc.text.magnifyingglass"
        case .webSearch: return "globe"
        case .notes: return "text.page"
        case .uninstall: return "trash"
        case .quicklinks: return "link"
        case .snippetsBrowse: return "curlybraces"
        case .askAIOptions: return "slider.horizontal.3"
        case .windowSwitcher: return "macwindow.on.rectangle"
        case .mention: return "at"
        }
    }

    private func detailLabel(for item: ALItem) -> String? {
        switch item.kind {
        case .clipboardHistory, .commandHistory, .conversations:
            return item.title
        case .searchAllSessions where vm.page == .root:
            return String(localized: "Sessions & Bots")
        case .unifiedSession:
            return String(localized: "Scope")
        case .command where vm.canOpenCommandCandidates:
            return String(localized: "View Command Candidates")
        case .agentPrompt:
            return String(localized: "Sessions & Bots")
        case .fileSearchQuery, .webSearchQuery where vm.page == .root:
            return item.title
        case .catalog where item.payload == QPCommandID.clipboardHistory.rawValue:
            return String(localized: "Clipboard History")
        default:
            return nil
        }
    }

    private func actionLabel(for item: ALItem) -> String {
        ALQuickActionsBuilder.primaryLabel(for: item)
    }
}

private struct ALTextPreview: View {
    let text: String
    let isMonospaced: Bool

    var body: some View {
        ScrollView {
            Text(text)
                .font(.system(size: 13, design: isMonospaced ? .monospaced : .default))
                .foregroundStyle(Color.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(22)
        }
        .background(ALVisualStyle.raised)
    }
}

private struct ALClipboardPreview: View {
    let item: ALItem
    @State private var info = ALClipboardContentInfo()
    @State private var image: NSImage?
    @State private var isLoading = true
    @State private var sourceAppPath: String?
    @State private var copiedPathFeedback = false
    @State private var copiedPathResetTask: Task<Void, Never>?
    @State private var copiedImageFeedback = false
    @State private var copiedImageResetTask: Task<Void, Never>?

    private var contentType: ALItem.ClipboardContentType { item.clipboardContentType ?? .text }
    private var locale: Locale {
        Locale(identifier: AdeckAppLanguage.normalize(
            ProcessInfo.processInfo.environment["ADECK_LANGUAGE"]
                ?? UserDefaults.standard.string(forKey: AdeckAppLanguage.defaultsKey)
        ).rawValue)
    }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                contentPreview
                    .frame(maxWidth: .infinity)
                    .frame(height: max(0, geometry.size.height * 0.54 - 1))
                    .clipped()
                Rectangle()
                    .fill(ALVisualStyle.hairline)
                    .frame(height: 1)
                information
                    .frame(height: geometry.size.height * 0.46)
            }
        }
        .background(ALVisualStyle.raised)
        .task(id: item) {
            info = ALClipboardContentInfo()
            image = nil
            isLoading = true
            copiedPathFeedback = false
            copiedPathResetTask?.cancel()
            copiedPathResetTask = nil
            copiedImageFeedback = false
            copiedImageResetTask?.cancel()
            copiedImageResetTask = nil
            sourceAppPath = item.clipboardMetadata?.sourceApp.flatMap {
                NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)?.path
            }
            let type = contentType
            let payload = item.payload
            let directory = type == .image ? AL.clipboardImageDirectory() : nil
            let loaded: (ALClipboardContentInfo, NSImage?) = await Task.detached(priority: .userInitiated) {
                let info = ALClipboardContentInfo.load(type: type, payload: payload, imageDirectory: directory)
                let decoded: NSImage? = if type == .image, let url = info.fileURL {
                    Self.loadDownsampledImage(at: url, maxPixelSize: 1200)
                } else {
                    nil
                }
                return (info, decoded)
            }.value
            guard !Task.isCancelled else { return }
            info = loaded.0
            image = loaded.1
            isLoading = false
        }
        .onDisappear {
            copiedPathResetTask?.cancel()
            copiedPathResetTask = nil
            copiedImageResetTask?.cancel()
            copiedImageResetTask = nil
        }
    }

    private nonisolated static func loadDownsampledImage(at url: URL, maxPixelSize: Int) -> NSImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return NSImage(contentsOf: url)
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        }
        return NSImage(contentsOf: url)
    }

    @ViewBuilder
    private var contentPreview: some View {
        switch contentType {
        case .image:
            if let image {
                GeometryReader { geometry in
                    ZStack(alignment: .topTrailing) {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(
                                width: max(0, geometry.size.width - 44),
                                height: max(0, geometry.size.height - 44)
                            )
                            .padding(22)
                            .frame(width: geometry.size.width, height: geometry.size.height)

                        Button {
                            copyPreviewImage()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: copiedImageFeedback ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 10.5, weight: .semibold))
                                if copiedImageFeedback {
                                    Text(String(localized: "Copied"))
                                        .font(.system(size: 10.5, weight: .medium))
                                }
                            }
                            .foregroundStyle(copiedImageFeedback ? Color.green : Color.secondary)
                            .padding(.horizontal, copiedImageFeedback ? 8 : 6)
                            .frame(height: 24)
                            .background(.regularMaterial, in: Capsule())
                            .overlay(
                                Capsule().stroke(ALVisualStyle.hairline, lineWidth: 0.75)
                            )
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(copiedImageFeedback ? String(localized: "Copied") : String(localized: "Copy Image"))
                        .accessibilityLabel(String(localized: "Copy Image"))
                        .padding(10)
                    }
                    .contextMenu {
                        Button {
                            copyPreviewImage()
                        } label: {
                            Label(String(localized: "Copy Image"), systemImage: "doc.on.doc")
                        }
                        if let fileURL = info.fileURL {
                            Divider()
                            Button {
                                FilePreviewController.shared.present(
                                    url: fileURL,
                                    fallbackToSystemOpen: true
                                )
                            } label: {
                                Label(String(localized: "Open in Preview"), systemImage: "eye")
                            }
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                            } label: {
                                Label(String(localized: "Reveal in Finder"), systemImage: "folder")
                            }
                            Button {
                                copyFilePath(fileURL.path(percentEncoded: false))
                            } label: {
                                Label(String(localized: "Copy Path"), systemImage: "link")
                            }
                        }
                    }
                }
            } else if isLoading {
                ProgressView()
                    .controlSize(.small)
            } else {
                Text("Preview unavailable")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
        case .file:
            ScrollView {
                VStack(spacing: 16) {
                    Image(systemName: "doc")
                        .font(.system(size: 42, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(item.payload)
                        .font(.system(size: 13, design: .monospaced))
                        .textSelection(.enabled)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(22)
            }
        case .text:
            ALTextPreview(text: ALClipboardContentInfo.previewText(item.payload), isMonospaced: false)
        }
    }

    private var information: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Information")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 10)
                informationRow("Source", value: sourceAppName,
                               icon: sourceAppPath.flatMap { ALAppIconCache.shared.icon(forPath: $0) })
                informationRow("Content type", value: contentTypeName)
                if let filePath = info.fileURL?.path, !filePath.isEmpty {
                    pathInformationRow(filePath)
                }
                if let count = info.characterCount {
                    informationRow("Characters", value: count.formatted(.number.locale(locale)))
                }
                if let count = info.wordCount {
                    informationRow("Words", value: count.formatted(.number.locale(locale)))
                }
                if let width = info.pixelWidth, let height = info.pixelHeight {
                    informationRow("Dimensions", value: "\(width) × \(height)")
                }
                if let count = info.byteCount {
                    informationRow(contentType == .image ? "Image size" : "File size",
                                   value: count.formatted(.byteCount(style: .file).locale(locale)))
                }
                if let date = item.clipboardMetadata?.lastCopiedAt {
                    informationRow("Last copied", value: date.formatted(
                        Date.FormatStyle(date: .abbreviated, time: .standard).locale(locale)))
                }
                if let count = item.clipboardMetadata?.copyCount {
                    informationRow("Copy count", value: count.formatted(.number.locale(locale)))
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
        }
    }

    private func copyPreviewImage() {
        let copied: Bool
        if let url = info.fileURL {
            copied = AdeckImageClipboard.copyImage(at: url)
        } else if let image {
            copied = AdeckImageClipboard.copyImage(image)
        } else {
            copied = false
        }
        guard copied else { return }
        copiedImageFeedback = true
        copiedImageResetTask?.cancel()
        copiedImageResetTask = Task {
            try? await Task.sleep(for: .milliseconds(1350))
            guard !Task.isCancelled else { return }
            copiedImageFeedback = false
        }
    }

    private func pathInformationRow(_ filePath: String) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                Text("Path")
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Spacer(minLength: 8)
                HStack(alignment: .top, spacing: 6) {
                    Text(verbatim: filePath)
                        .font(.system(size: 11.5, design: .monospaced))
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        copyFilePath(filePath)
                    } label: {
                        Image(systemName: copiedPathFeedback ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(copiedPathFeedback ? Color.green : Color.secondary)
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(copiedPathFeedback ? String(localized: "Copied") : String(localized: "Copy Path"))
                }
                .help(filePath)
            }
            .font(.system(size: 12))
            .padding(.vertical, 7)
            .contextMenu {
                Button {
                    copyFilePath(filePath)
                } label: {
                    Label(String(localized: "Copy Path"), systemImage: "doc.on.doc")
                }
                if FileManager.default.fileExists(atPath: filePath) {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: filePath)])
                    } label: {
                        Label(String(localized: "Reveal in Finder"), systemImage: "folder")
                    }
                }
            }
            Rectangle()
                .fill(ALVisualStyle.hairline.opacity(0.5))
                .frame(height: 1)
        }
    }

    private func copyFilePath(_ filePath: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(filePath, forType: .string)
        copiedPathFeedback = true
        copiedPathResetTask?.cancel()
        copiedPathResetTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copiedPathFeedback = false
        }
    }

    private func informationRow(_ title: LocalizedStringKey, value: String, icon: NSImage? = nil) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                Text(title)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                HStack(spacing: 5) {
                    if let icon {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 16, height: 16)
                    }
                    Text(value)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
                .help(value)
            }
            .font(.system(size: 12))
            .padding(.vertical, 7)
            Rectangle()
                .fill(ALVisualStyle.hairline.opacity(0.5))
                .frame(height: 1)
        }
    }

    private var sourceAppName: String {
        guard let bundleID = item.clipboardMetadata?.sourceApp else { return String(localized: "Unknown") }
        guard let sourceAppPath else { return bundleID }
        return ALAppNameCache.shared.displayName(forPath: sourceAppPath, fallback: bundleID)
    }

    private var contentTypeName: String {
        switch contentType {
        case .text: return String(localized: "Text")
        case .file: return String(localized: "File")
        case .image: return String(localized: "Image")
        }
    }
}

private struct ALConversationPreview: View {
    @ObservedObject private var store = AdeckDaemonStore.shared
    let conversationID: String
    let onOpenInAdeckDaemon: () -> Void

    private var summary: AdeckDaemonConversationSummary? {
        store.sessions.first { $0.id == conversationID }
    }

    private var snapshot: AdeckDaemonConversationSnapshot? {
        store.cachedSnapshot(for: conversationID)
    }

    private var visibleMessages: [AdeckDaemonMessage] {
        (snapshot?.messages ?? []).filter { message in
            !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private var isActiveRun: Bool {
        if let state = snapshot?.activeRun?.state {
            return state.isActive && state != .awaitingConfiguration
        }
        if let summary, summary.hasActiveRun, let state = summary.activeRunState {
            return state.isActive && state != .awaitingConfiguration
        }
        return false
    }

    private var isAwaitingConfiguration: Bool {
        snapshot?.activeRun?.state == .awaitingConfiguration
            || (summary?.hasActiveRun == true && summary?.activeRunState == .awaitingConfiguration)
    }

    private var isFailed: Bool {
        snapshot?.activeRun?.state == .failed
            || summary?.activeRunState == .failed
            || snapshot?.messages.last(where: { $0.role == .assistant })?.status == .failed
    }

    private var displayTitle: String {
        if let title = snapshot?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        if let summary {
            return ALViewModel.displayTitle(for: summary)
        }
        return String(localized: "Conversation")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                AdeckAgentIcon(phase: phase, size: 26)
                    .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(status)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button(action: onOpenInAdeckDaemon) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(String(localized: "Open Bots"))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider().opacity(0.35)

            ScrollViewReader { proxy in
                ScrollView {
                    // Use eager VStack rather than LazyVStack: hosting SwiftUI
                    // `.textSelection(.enabled)` (SelectionOverlay) inside a
                    // LazyVStack on macOS 26 can trigger an infinite
                    // `LazyLayoutViewCache` / `AllItemsPhaseMutation` hang.
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(visibleMessages) { message in
                            ALChatBubble(message: message)
                        }
                        ALStreamingChatBubble(
                            streaming: store.streamingBuffer,
                            conversationID: conversationID,
                            isActiveRun: isActiveRun,
                            baseDirectory: nil,
                            scrollProxy: proxy,
                            bottomAnchorID: Self.bottomID
                        )
                        Color.clear
                            .frame(height: 1)
                            .id(Self.bottomID)
                    }
                    .padding(14)
                }
                .onAppear { scrollToBottom(proxy) }
                .onChange(of: visibleMessages.count) { _, _ in scrollToBottom(proxy) }
                .onChange(of: visibleMessages.last?.content.count ?? 0) { _, _ in scrollToBottom(proxy) }
            }
        }
        .background(ALVisualStyle.raised)
        .task(id: conversationID) {
            store.loadPreviewSnapshotIfNeeded(for: conversationID)
        }
    }

    private static let bottomID = "al.conversation.preview.bottom"

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        DispatchQueue.main.async {
            proxy.scrollTo(Self.bottomID, anchor: .bottom)
        }
    }

    private var phase: AdeckAgentIcon.Phase {
        if isActiveRun { return .thinking }
        if isFailed { return .failed }
        return .done
    }

    private var status: String {
        if isAwaitingConfiguration { return String(localized: "Waiting for confirmation") }
        if isActiveRun { return String(localized: "Thinking…") }
        if isFailed { return String(localized: "Failed") }
        return String(localized: "Done")
    }
}

private struct ALDirectoryMenu: View {
    @ObservedObject var vm: ALViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "folder.badge.gearshape")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ALVisualStyle.accentBright)
                Text(String(localized: "Working Directory"))
                    .font(.system(size: 11.5, weight: .semibold))
                Spacer()
                Text(String(localized: "Current"))
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)

            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.green.opacity(0.85))
                Text(vm.effectiveCwdDisplay)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 5)
            .help(vm.effectiveCwd)

            let recents = Array(vm.recentRunDirectories.prefix(5))
            if !recents.isEmpty {
                Text(String(localized: "Recent"))
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .tracking(0.6)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 10)
                    .padding(.top, 4)

                ForEach(Array(recents.enumerated()), id: \.element) { idx, path in
                    ALDirectoryMenuRow(
                        path: path,
                        isSelected: vm.directoryMenuSelectedIndex == idx
                    ) {
                        vm.setRunDirectory(path)
                    }
                }
            }

            ALDirectoryActionRow(
                title: String(localized: "Choose Folder…", comment: "AgenticLauncher: pick a working directory"),
                systemImage: "folder.badge.plus",
                isSelected: vm.directoryMenuSelectedIndex == recents.count,
                action: vm.chooseRunDirectory
            )
        }
        .padding(6)
        .frame(width: 310)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(ALVisualStyle.commandPaletteBackground)
                    .blendMode(.color)
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(ALVisualStyle.hairline, lineWidth: 1)
            }
            .compositingGroup()
        )
        .shadow(color: Color.black.opacity(0.42), radius: 18, y: 8)
    }
}

private struct ALDirectoryMenuRow: View {
    let path: String
    var isSelected: Bool = false
    let action: () -> Void
    @State private var hovering = false

    private var highlighted: Bool { hovering || isSelected }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(highlighted ? ALVisualStyle.accentBright : Color.secondary)
                    .frame(width: 16)
                Text(ALViewModel.displayPath(path))
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.left")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .opacity(highlighted ? 1 : 0)
            }
            .foregroundStyle(highlighted ? Color.primary : Color.secondary)
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(highlighted ? ALVisualStyle.accent.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(path)
        .contextMenu {
            Button(action: action) {
                Label("Use Directory", systemImage: "checkmark.circle")
            }
            Divider()
            Button {
                QPPaster.copyText(path)
            } label: {
                Label("Copy Path", systemImage: "doc.on.doc")
            }
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            } label: {
                Label("Reveal in Finder", systemImage: "folder")
            }
        }
    }
}

private struct ALDirectoryActionRow: View {
    let title: String
    let systemImage: String
    var isSelected: Bool = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ALVisualStyle.accentBright)
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill((hovering || isSelected) ? ALVisualStyle.accent.opacity(0.14) : Color.primary.opacity(0.025))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct ALResultRow: View {
    let item: ALItem
    let selected: Bool
    let showsSubtitle: Bool
    let highlightQuery: String
    var shortcutBadge: String?
    let selectedBotID: String
    let onSelectBot: (String) -> Void
    let onOpenAdeckDaemon: () -> Void
    @ObservedObject private var adeckDaemonStore = AdeckDaemonStore.shared

    private var accentSwiftUIColor: Color {
        switch item.accentColor {
        case .blue: return AdeckHighlight.foreground
        case .orange: return .orange
        case .green: return .green
        case .purple: return .purple
        case .gray: return .secondary
        case .red: return .red
        }
    }

    private var highlightedTitle: AttributedString {
        var attr = AttributedString(item.title)
        let q = highlightQuery.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, item.kind != .agentPrompt, item.kind != .calculator else { return attr }
        let offsets = QPSearch.matchedCharacterOffsets(query: q, candidate: item.title)
        guard !offsets.isEmpty else { return attr }
        let chars = Array(item.title)
        var currentIndex = attr.startIndex
        for idx in chars.indices {
            let nextIndex = attr.index(afterCharacter: currentIndex)
            if offsets.contains(idx) {
                attr[currentIndex..<nextIndex].font = .system(size: 14, weight: .bold)
                attr[currentIndex..<nextIndex].foregroundColor = selected ? .primary : ALVisualStyle.accent
            }
            currentIndex = nextIndex
        }
        return attr
    }

    var body: some View {
        Group {
            if item.kind == .calculator {
                calculatorContent
            } else {
                defaultContent
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, item.kind == .calculator ? 11 : 8)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(selected ? ALVisualStyle.selected : Color.clear)
        )
        .padding(.horizontal, 7)
    }

    private var defaultContent: some View {
        HStack(spacing: 12) {
            iconBadge
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(highlightedTitle)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .truncationMode(item.kind == .directory ? .head : .tail)
                if let category = item.category, !category.isEmpty {
                    Text(category)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if showsSubtitle {
                if item.kind == .agentPrompt {
                    let availableBots: [VaultAgentProfile] = {
                        let enabled = adeckDaemonStore.bots.filter { $0.enabled && $0.deletedAt == nil }
                        return enabled.isEmpty
                            ? [adeckDaemonStore.resolvedBot(forID: selectedBotID)]
                            : enabled
                    }()
                    let activeBot = ALViewModel.resolveSelectedBot(
                        selectedBotID: selectedBotID,
                        in: availableBots
                    )
                    Menu {
                        Section(String(localized: "Bots")) {
                            ForEach(availableBots, id: \.id) { bot in
                                Button {
                                    onSelectBot(bot.id)
                                } label: {
                                    if bot.id == activeBot.id {
                                        Label(ALViewModel.botDisplayName(bot), systemImage: "checkmark")
                                    } else {
                                        Text(ALViewModel.botDisplayName(bot))
                                    }
                                }
                            }
                        }
                        if ExperimentalFeaturesSettings.isAdeckDaemonEnabled() {
                            Divider()
                            Button(String(localized: "Open Bots"), action: onOpenAdeckDaemon)
                            Button(String(localized: "Open Bots Settings")) {
                                AdeckDaemonHubStatus.shared.openSettings(tab: .runtime)
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(ALViewModel.botDisplayName(activeBot))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            Color.primary.opacity(0.055),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                    }
                    .menuIndicator(.hidden)
                    .menuStyle(.borderlessButton)
                    .onAppear {
                        adeckDaemonStore.refreshBots()
                    }
                    .fixedSize()
                    .help(String(localized: "Select Bot"))
                } else {
                    Text(item.subtitle ?? "")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            if let shortcutBadge {
                Text(verbatim: shortcutBadge)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        Color.primary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                    )
            }
        }
    }

    /// Calculator row: expression, prominent result, and operation label.
    private var calculatorContent: some View {
        HStack(spacing: 12) {
            iconBadge
            Text(item.title)
                .font(.system(size: 15))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "arrow.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.secondary)
            Text(item.payload)
                .font(.system(size: 18, weight: .semibold, design: .rounded))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
            Spacer()
            if let s = item.subtitle, !s.isEmpty {
                Text(s)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var conversationPhase: AdeckAgentIcon.Phase {
        guard let summary = AdeckDaemonStore.shared.sessions.first(where: { $0.id == item.payload }) else {
            return .done
        }
        if summary.hasActiveRun, let state = summary.activeRunState {
            if state == .failed { return .failed }
            if state.isActive, state != .awaitingConfiguration { return .thinking }
        }
        if summary.activeRunState == .failed { return .failed }
        return .done
    }

    private var iconBadge: some View {
        Group {
            if item.kind == .conversation {
                AdeckAgentIcon(phase: conversationPhase, size: 26)
                    .frame(width: 26, height: 26)
            } else if item.kind == .agentPrompt {
                AdeckDaemonIcon(size: 22, style: .branded)
                    .frame(width: 28, height: 28)
            } else if item.kind == .liveTerminal,
                      let agentSource = item.agentSource,
                      !agentSource.isEmpty {
                AgentBrandIcon(
                    source: agentSource,
                    size: 16,
                    status: item.agentBadgeStatus?.agentStatus
                )
                .frame(width: 26, height: 26)
                .background(
                    Color.primary.opacity(selected ? 0.14 : 0.07),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
            } else if item.kind == .app, let img = ALAppIconCache.shared.icon(forPath: item.payload) {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 26, height: 26)
            } else {
                Image(systemName: item.systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(accentSwiftUIColor)
                    .frame(width: 26, height: 26)
                    .background(
                        accentSwiftUIColor.opacity(selected ? 0.22 : 0.12),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
            }
        }
    }
}

/// SwiftUI `TextField` does not become first responder when an NSPanel first appears,
/// so this wrapper focuses the native field once it is attached to the panel window.
struct ALSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let onReady: (NSTextField) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = ALSearchNSTextField()
        field.placeholderString = placeholder
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 17, weight: .regular)
        field.configureSingleLineBehavior()
        field.delegate = context.coordinator
        field.onNewlineInsert = { [weak coordinator = context.coordinator] raw, range, editor in
            coordinator?.handleNewlineInsert(raw, replacementRange: range, in: editor)
        }
        context.coordinator.syncFromModel(text, to: field, updateCaret: false)
        field.onMoveToWindow = onReady
        onReady(field)
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        if let field = nsView as? ALSearchNSTextField {
            field.onMoveToWindow = onReady
            field.onNewlineInsert = { [weak coordinator = context.coordinator] raw, range, editor in
                coordinator?.handleNewlineInsert(raw, replacementRange: range, in: editor)
            }
        }
        nsView.placeholderString = placeholder
        context.coordinator.syncFromModel(text, to: nsView, updateCaret: true)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ALSearchField
        private var preservedMultilineQuery: String?
        private var preservedDisplayText: String?

        init(_ parent: ALSearchField) { self.parent = parent }

        func syncFromModel(_ text: String, to field: NSTextField, updateCaret: Bool) {
            let state = ALSearchFieldTextPolicy.displayState(for: text)
            preservedMultilineQuery = state.preservedMultilineQuery
            preservedDisplayText = state.preservedMultilineQuery != nil ? state.displayText : nil

            if field.stringValue != state.displayText {
                field.stringValue = state.displayText
                if updateCaret {
                    // Keep the caret at the end after programmatic updates (e.g. skill
                    // insertion) so the user can continue typing the prompt.
                    field.currentEditor()?.selectedRange = NSRange(
                        location: (state.displayText as NSString).length,
                        length: 0
                    )
                }
            }
        }

        func handleNewlineInsert(_ raw: String, replacementRange: NSRange, in editor: ALSearchFieldEditor) {
            let current = editor.string as NSString
            let clampedLocation = min(max(0, replacementRange.location), current.length)
            let clampedLength = min(max(0, replacementRange.length), current.length - clampedLocation)
            let clampedRange = NSRange(location: clampedLocation, length: clampedLength)

            let pastedState = ALSearchFieldTextPolicy.displayState(for: raw)
            if pastedState.preservedMultilineQuery == nil {
                preservedMultilineQuery = nil
                preservedDisplayText = nil
                editor.insertText(pastedState.displayText, replacementRange: clampedRange)
                return
            }

            let merged = current.replacingCharacters(in: clampedRange, with: raw)
            let finalState = ALSearchFieldTextPolicy.displayState(for: merged)
            preservedMultilineQuery = finalState.preservedMultilineQuery
            preservedDisplayText = finalState.preservedMultilineQuery != nil ? finalState.displayText : nil
            editor.replaceAllDisplayedText(finalState.displayText)
            let targetQuery = finalState.preservedMultilineQuery ?? finalState.displayText
            if parent.text != targetQuery {
                parent.text = targetQuery
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let currentValue = field.stringValue
            if let preservedDisplayText,
               let preservedMultilineQuery,
               currentValue == preservedDisplayText {
                if parent.text != preservedMultilineQuery {
                    parent.text = preservedMultilineQuery
                }
                return
            }
            if ALSearchFieldTextPolicy.containsNewline(currentValue) {
                let state = ALSearchFieldTextPolicy.displayState(for: currentValue)
                preservedMultilineQuery = state.preservedMultilineQuery
                preservedDisplayText = state.preservedMultilineQuery != nil ? state.displayText : nil
                if let editor = field.currentEditor() as? ALSearchFieldEditor {
                    editor.replaceAllDisplayedText(state.displayText)
                } else {
                    field.stringValue = state.displayText
                }
                let targetQuery = state.preservedMultilineQuery ?? state.displayText
                if parent.text != targetQuery {
                    parent.text = targetQuery
                }
                return
            }
            preservedMultilineQuery = nil
            preservedDisplayText = nil
            if parent.text != currentValue {
                parent.text = currentValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))
                || commandSelector == #selector(NSResponder.insertLineBreak(_:))
                || commandSelector == #selector(NSResponder.insertParagraphSeparator(_:)) {
                return true
            }
            return false
        }
    }
}

/// Native search field whose empty trailing area starts a smooth window drag
/// when dragged, while clicks without drag focus the field and place the caret
/// at the end of the text.
final class ALSearchNSTextField: NSTextField {
    var onMoveToWindow: ((NSTextField) -> Void)?
    var onNewlineInsert: ((String, NSRange, ALSearchFieldEditor) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureSingleLineBehavior()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureSingleLineBehavior()
    }

    func configureSingleLineBehavior() {
        usesSingleLineMode = true
        maximumNumberOfLines = 1
        lineBreakMode = .byTruncatingTail
        clipsToBounds = true
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        if let textFieldCell = cell as? NSTextFieldCell {
            textFieldCell.usesSingleLineMode = true
            textFieldCell.wraps = false
            textFieldCell.truncatesLastVisibleLine = true
            textFieldCell.lineBreakMode = .byTruncatingTail
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        onMoveToWindow?(self)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else {
            super.mouseDown(with: event)
            return
        }
        let localPoint = convert(event.locationInWindow, from: nil)
        let usedTextMaxX: CGFloat
        if stringValue.isEmpty {
            usedTextMaxX = 0
        } else {
            let titleRect = cell?.titleRect(forBounds: bounds) ?? bounds
            usedTextMaxX = titleRect.minX + attributedStringValue.size().width
        }

        guard ALSearchDragHitPolicy.isEmptyDragRegion(
            localPointX: localPoint.x,
            text: stringValue,
            usedTextMaxX: usedTextMaxX,
            hasShiftModifier: event.modifierFlags.contains(.shift),
            clickCount: event.clickCount
        ) else {
            super.mouseDown(with: event)
            return
        }

        ALWindowDragTracker.trackEmptySpaceDrag(initialEvent: event, in: window) { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self)
            let end = (self.stringValue as NSString).length
            self.currentEditor()?.selectedRange = NSRange(location: end, length: 0)
        }
    }
}

/// Makes every non-interactive pixel of a header region initiate native macOS
/// window dragging without stealing clicks from SwiftUI buttons or text fields.
private struct ALWindowDragRegionModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: ALSearchDragHitPolicy.dragStartDistance)
                    .onChanged { _ in
                        guard let event = NSApp.currentEvent,
                              event.type == .leftMouseDragged || event.type == .leftMouseDown,
                              let window = event.window else { return }
                        window.performDrag(with: event)
                    }
            )
    }
}

private extension View {
    func alWindowDragRegion() -> some View {
        modifier(ALWindowDragRegionModifier())
    }
}

// MARK: - Root container (search list <-> chat detail)

/// Switches between launcher search/chat content and its retained PTY surface.
private struct ALRootView: View {
    @ObservedObject var vm: ALViewModel
    @ObservedObject var terminalController: ALController
    let onSearchFieldReady: (NSTextField) -> Void
    let onDismiss: () -> Void

    var body: some View {
        let backgroundColor = ALVisualStyle.commandPaletteBackground
        let scheme: ColorScheme = NSColor(backgroundColor).isLightColor ? .light : .dark

        Group {
            if terminalController.showingTerminal && terminalController.hasLauncherTerminal {
                ALLauncherTerminalView(controller: terminalController)
            } else {
                launcherContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                Rectangle()
                    .fill(backgroundColor.opacity(0.9))
            }
            .compositingGroup()
            .ignoresSafeArea()
        )
        .clipShape(RoundedRectangle(cornerRadius: ALVisualStyle.cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: ALVisualStyle.cornerRadius, style: .continuous)
                .strokeBorder(ALVisualStyle.outline, lineWidth: 1)
        )
        .overlay { toastOverlay }
        .environment(\.colorScheme, scheme)
        .animation(.easeInOut(duration: 0.18), value: vm.toast)
    }

    @ViewBuilder
    private var toastOverlay: some View {
        if let toast = vm.toast {
            VStack {
                Spacer()
                HStack(spacing: 8) {
                    Image(systemName: toast.systemImage)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(ALVisualStyle.accent)
                    Text(toast.message)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(ALVisualStyle.outline, lineWidth: 1))
                .shadow(color: Color.black.opacity(0.24), radius: 10, y: 3)
                .padding(.bottom, 48)
            }
            .transition(.opacity.combined(with: .move(edge: .bottom)))
            .allowsHitTesting(false)
        }
    }

    private var launcherContent: some View {
        Group {
            if vm.isCreatingSnippet {
                ALSnippetEditorView(vm: vm)
            } else if let id = vm.activeConversationID {
                ALChatDetailView(
                    vm: vm,
                    conversationID: id,
                    onOpenInAdeckDaemon: {
                        terminalController.openInAdeckDaemon(conversationID: id)
                    },
                    onBack: { vm.activeConversationID = nil }
                )
            } else {
                ALSearchView(
                    vm: vm,
                    hasTerminal: terminalController.hasLauncherTerminal,
                    onOpenTerminal: terminalController.showLauncherTerminal,
                    onOpenInAdeckDaemon: { conversationID in
                        terminalController.openInAdeckDaemon(conversationID: conversationID)
                    },
                    onSearchFieldReady: onSearchFieldReady,
                    onDismiss: onDismiss
                )
            }
        }
    }
}

private struct ALLauncherTerminalView: View {
    @ObservedObject var controller: ALController

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: controller.showLauncherSearch) {
                    Image(systemName: "chevron.left")
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Back to Launcher"))
                .accessibilityLabel(String(localized: "Back to Launcher"))

                Button(action: controller.toggleLauncherTerminalTabRail) {
                    Image(systemName: "sidebar.left")
                        .foregroundStyle(
                            controller.isLauncherTerminalTabRailCollapsed
                                ? Color.secondary
                                : Color.primary
                        )
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(
                    controller.isLauncherTerminalTabRailCollapsed
                        ? String(localized: "Expand left sidebar")
                        : String(localized: "Collapse left sidebar")
                )
                .accessibilityLabel(
                    controller.isLauncherTerminalTabRailCollapsed
                        ? String(localized: "Expand left sidebar")
                        : String(localized: "Collapse left sidebar")
                )

                Spacer(minLength: 8)

                Button(action: controller.askAdeckDaemonFromLauncherTerminal) {
                    Label(String(localized: "Ask Bot"), systemImage: "sparkles")
                }
                .buttonStyle(.plain)
                .help(String(localized: "Ask Bot about this terminal (⇧⌘A)"))

                Button(action: controller.moveLauncherTerminalToNewWindow) {
                    Label(String(localized: "Move to New Window"), systemImage: "macwindow.badge.plus")
                }
                .buttonStyle(.plain)

                Button(action: controller.toggleLauncherTerminalPin) {
                    Image(systemName: controller.isLauncherTerminalPinned ? "pin.fill" : "pin")
                        .foregroundStyle(
                            controller.isLauncherTerminalPinned
                                ? ALVisualStyle.accent
                                : Color.primary
                        )
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(
                                    controller.isLauncherTerminalPinned
                                        ? ALVisualStyle.accent.opacity(0.18)
                                        : Color.clear
                                )
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(
                    controller.isLauncherTerminalPinned
                        ? String(localized: "Unpin from Top")
                        : String(localized: "Pin on Top of All Windows")
                )
                .accessibilityLabel(
                    controller.isLauncherTerminalPinned
                        ? String(localized: "Unpin from Top")
                        : String(localized: "Pin on Top of All Windows")
                )

                Button(action: controller.hideLauncher) {
                    Image(systemName: "eye.slash")
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Hide"))
                .accessibilityLabel(String(localized: "Hide"))
            }
            .font(.system(size: 11.5, weight: .medium))
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(Color.primary.opacity(0.045))
            .alWindowDragRegion()

            Divider().opacity(0.35)
            HStack(spacing: 0) {
                ALLauncherTerminalTabRail(controller: controller)
                Divider().opacity(0.35)
                TerminalView(
                    ghostty: controller.ghostty,
                    viewModel: controller,
                    delegate: controller,
                    showsRightSidebar: false
                )
            }
            .animation(
                .easeInOut(duration: TabRailCompactMetrics.transitionDuration),
                value: controller.isLauncherTerminalTabRailCollapsed
            )
        }
    }
}

private struct ALLauncherTerminalTabRail: View {
    @ObservedObject var controller: ALController
    @StateObject private var commandKeyMonitor = CommandKeyMonitor()
    @State private var hoveredTabID: UUID?
    @State private var isNewTabHovered = false
    @State private var statusRefreshToken = 0

    var body: some View {
        let _ = statusRefreshToken
        let isCollapsed = controller.isLauncherTerminalTabRailCollapsed

        Group {
            if isCollapsed {
                compactRail
            } else {
                expandedRail
            }
        }
        .frame(width: ALLauncherTerminalTabRailLayout.width(isCollapsed: isCollapsed))
        .background(Color.primary.opacity(0.025))
        .onAppear { commandKeyMonitor.start() }
        .onDisappear { commandKeyMonitor.stop() }
        .onReceive(NotificationCenter.default.publisher(for: .ghosttyAgentAttentionDidChange)) { _ in
            guard controller.isLauncherTerminalVisible else { return }
            statusRefreshToken &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .agentSessionStateDidChange)) { note in
            guard controller.isLauncherTerminalVisible else { return }
            if let affectedIDs = note.userInfo?[Notification.Name.agentSessionSurfaceIDsKey] as? [String] {
                let affectedSet = Set(affectedIDs)
                let matchesLauncher = controller.launcherTerminalSurfaces.contains {
                    affectedSet.contains($0.id.uuidString)
                }
                guard matchesLauncher else { return }
            }
            statusRefreshToken &+= 1
        }
    }

    private var compactRail: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: TabRailCompactMetrics.tileSpacing) {
                    ForEach(Array(controller.launcherTabs.enumerated()), id: \.element.id) { index, tab in
                        compactTabButton(tab, index: index)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, TabRailCompactMetrics.horizontalPadding)
                .padding(.vertical, TabRailCompactMetrics.verticalPadding)
            }
            .scrollIndicators(.hidden)

            Divider().opacity(0.35)
            compactNewTabButton
        }
    }

    private func compactTabButton(_ tab: ALController.LauncherTab, index: Int) -> some View {
        let selected = tab.id == controller.selectedLauncherTabID
        let hovered = hoveredTabID == tab.id
        let tint = ALVisualStyle.accent
        let fillColor: Color = {
            if selected { return tint.opacity(TabRailCompactMetrics.selectedFillOpacity) }
            if hovered { return Color.primary.opacity(TabRailCompactMetrics.hoveredUnselectedFillOpacity) }
            return Color.primary.opacity(TabRailCompactMetrics.unselectedFillOpacity)
        }()
        let iconColor: Color = selected ? tint : Color.secondary
        let tooltip: String = {
            if let shortcut = controller.launcherTabShortcutHint(at: index) {
                return "\(tab.title) (\(shortcut))"
            }
            return tab.title
        }()

        return Button {
            controller.selectLauncherTab(tab.id)
        } label: {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: TabRailCompactMetrics.tileCornerRadius, style: .continuous)
                    .fill(fillColor)
                    .overlay(
                        RoundedRectangle(cornerRadius: TabRailCompactMetrics.tileCornerRadius, style: .continuous)
                            .strokeBorder(
                                selected ? tint.opacity(TabRailCompactMetrics.selectedBorderOpacity) : Color.clear,
                                lineWidth: 1
                            )
                    )

                Image(systemName: "terminal")
                    .font(.system(
                        size: TabRailCompactMetrics.iconFontSize,
                        weight: selected ? .semibold : .regular
                    ))
                    .foregroundStyle(iconColor)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let statusColor = tab.compactStatusColor {
                    Circle()
                        .fill(statusColor)
                        .frame(
                            width: TabRailCompactMetrics.statusDotSize,
                            height: TabRailCompactMetrics.statusDotSize
                        )
                        .padding(TabRailCompactMetrics.statusDotPadding)
                }
            }
            .frame(
                width: TabRailCompactMetrics.tileSize,
                height: TabRailCompactMetrics.tileSize
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering in
            hoveredTabID = isHovering ? tab.id : (hoveredTabID == tab.id ? nil : hoveredTabID)
        }
        .help(tooltip)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu { tabContextMenu(for: tab) }
    }

    private var compactNewTabButton: some View {
        Button(action: controller.newLauncherTab) {
            Image(systemName: "plus")
                .font(.system(size: TabRailCompactMetrics.newTabIconSize, weight: .semibold))
                .foregroundStyle(isNewTabHovered ? Color.primary : Color.secondary)
                .frame(
                    width: TabRailCompactMetrics.tileSize,
                    height: TabRailCompactMetrics.tileSize
                )
                .background(
                    RoundedRectangle(cornerRadius: TabRailCompactMetrics.tileCornerRadius, style: .continuous)
                        .fill(isNewTabHovered ? Color.primary.opacity(0.06) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isNewTabHovered = $0 }
        .help(
            ShortcutTooltipFormatter.tooltip(
                String(localized: "New Tab"),
                ghosttyAction: "new_tab",
                fallback: "⌘T"
            )
        )
        .accessibilityLabel(String(localized: "New Tab"))
        .padding(.vertical, TabRailCompactMetrics.newTabVerticalPadding)
    }

    private var expandedRail: some View {
        VStack(spacing: 8) {
            ScrollView {
                LazyVStack(spacing: TabRailCompactMetrics.tileSpacing) {
                    ForEach(Array(controller.launcherTabs.enumerated()), id: \.element.id) { index, tab in
                        let selected = tab.id == controller.selectedLauncherTabID
                        Button {
                            controller.selectLauncherTab(tab.id)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "terminal")
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text(tab.title)
                                    .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 0)
                                if let statusColor = tab.compactStatusColor {
                                    Circle()
                                        .fill(statusColor)
                                        .frame(
                                            width: TabRailCompactMetrics.statusDotSize,
                                            height: TabRailCompactMetrics.statusDotSize
                                        )
                                }
                                if commandKeyMonitor.isCommandHeld,
                                   controller.launcherPanelIsKey,
                                   let shortcut = controller.launcherTabShortcutHint(at: index) {
                                    Text(verbatim: shortcut)
                                        .font(.system(size: 9.5, design: .rounded))
                                        .foregroundStyle(.tertiary)
                                } else {
                                    Text("\(index + 1)")
                                        .font(.system(size: 9.5, design: .rounded))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                            .padding(.horizontal, 9)
                            .frame(height: 30)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(selected
                                          ? AdeckHighlight.accent.opacity(0.2)
                                          : Color.primary.opacity(0.035))
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(tab.title)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .contextMenu { tabContextMenu(for: tab) }
                    }
                }
            }

            Button(action: controller.newLauncherTab) {
                Label(String(localized: "New Tab"), systemImage: "plus")
                    .font(.system(size: 11, weight: .medium))
                    .frame(maxWidth: .infinity)
                    .frame(height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.primary.opacity(0.055))
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(8)
    }

    @ViewBuilder
    private func tabContextMenu(for tab: ALController.LauncherTab) -> some View {
        Button {
            controller.selectLauncherTab(tab.id)
        } label: {
            Label("Focus Tab", systemImage: "terminal")
        }
        Button {
            controller.newLauncherTab()
        } label: {
            Label("New Tab", systemImage: "plus")
        }
        Divider()
        Button(role: .destructive) {
            controller.closeLauncherTab(tab.id)
        } label: {
            Label("Close Tab", systemImage: "xmark")
        }
    }
}

// MARK: - Snippet editor

private struct ALSnippetEditorView: View {
    @ObservedObject var vm: ALViewModel
    @State private var name = ""
    @State private var keyword = ""
    @State private var expansion = ""
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case name, keyword, expansion
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !expansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.35)
            editor
            Divider().opacity(0.35)
            actions
        }
        .onAppear {
            if let existing = vm.editingSnippet {
                name = existing.name
                keyword = existing.keyword
                expansion = existing.expansion
            }
            focusedField = .name
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button(action: vm.cancelSnippetCreation) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .help(ShortcutTooltipFormatter.tooltip(String(localized: "Back to search"), shortcut: "Esc"))

            Image(systemName: "curlybraces")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.green)
                .frame(width: 32, height: 32)
                .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                .allowsHitTesting(false)

            VStack(alignment: .leading, spacing: 2) {
                Text(vm.editingSnippetID == nil
                     ? String(localized: "Create Snippet")
                     : String(localized: "Edit Snippet"))
                    .font(.system(size: 16, weight: .semibold))
                Text(String(localized: "Supports {date}, {time}, {clipboard}, {selection}, {cwd}, {git_branch}, {uuid}, and {cursor}."))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .allowsHitTesting(false)
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .alWindowDragRegion()
    }

    private var editor: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                fieldLabel(String(localized: "Name"), required: true)
                TextField(String(localized: "Name"), text: $name)
                    .textFieldStyle(.plain)
                    .focused($focusedField, equals: .name)
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(fieldBackground)

                fieldLabel(String(localized: "Keyword"), required: false)
                TextField(String(localized: "Example: ;signature"), text: $keyword)
                    .textFieldStyle(.plain)
                    .focused($focusedField, equals: .keyword)
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(fieldBackground)
                Text(String(localized: "Optional. Typing this keyword can expand the snippet anywhere."))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .padding(.top, -12)

                fieldLabel(String(localized: "Expansion"), required: true)
                TextEditor(text: $expansion)
                    .font(.system(size: 12.5, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .focused($focusedField, equals: .expansion)
                    .padding(8)
                    .frame(minHeight: 130)
                    .background(fieldBackground)
                Text(String(localized: "Supports {date}, {time}, {clipboard}, and {uuid}."))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .padding(.top, -12)
            }
            .padding(.horizontal, 72)
            .padding(.vertical, 22)
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Spacer()
            Button(String(localized: "Cancel"), action: vm.cancelSnippetCreation)
                .buttonStyle(.bordered)
            Button(String(localized: "Save")) {
                vm.saveNewSnippet(name: name, keyword: keyword, expansion: expansion)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canSave)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var fieldBackground: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.primary.opacity(0.055))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
            )
    }

    private func fieldLabel(_ title: String, required: Bool) -> some View {
        HStack(spacing: 3) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
            if required {
                Text(verbatim: "*")
                    .foregroundStyle(Color.red)
            }
        }
    }
}

// MARK: - Chat detail

/// In-panel quick chat view for a AdeckDaemon conversation: transcript + follow-up input.
private struct ALChatDetailView: View {
    @ObservedObject var vm: ALViewModel
    @ObservedObject private var store = AdeckDaemonStore.shared
    @ObservedObject private var adeckDaemonSettings = AdeckDaemonSettings.shared
    @Environment(\.colorScheme) private var colorScheme
    let conversationID: String
    let onOpenInAdeckDaemon: () -> Void
    let onBack: () -> Void

    private var snapshot: AdeckDaemonConversationSnapshot? {
        store.cachedSnapshot(for: conversationID)
    }

    private var summary: AdeckDaemonConversationSummary? {
        store.sessions.first { $0.id == conversationID }
    }

    private var visibleMessages: [AdeckDaemonMessage] {
        (snapshot?.messages ?? []).filter { message in
            !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private var isActiveRun: Bool {
        if let state = snapshot?.activeRun?.state {
            return state.isActive && state != .awaitingConfiguration
        }
        return false
    }

    private var isAwaitingConfiguration: Bool {
        if snapshot?.activeRun?.state == .awaitingConfiguration {
            return true
        }
        if let plan = snapshot?.plan, plan.state == .awaitingConfiguration,
           !store.isConfigurationConfirmed(planID: plan.id) {
            return true
        }
        return false
    }

    private var isFailed: Bool {
        snapshot?.activeRun?.state == .failed
            || snapshot?.messages.last(where: { $0.role == .assistant })?.status == .failed
    }

    private var displayTitle: String {
        if let title = snapshot?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        if let summary {
            return ALViewModel.displayTitle(for: summary)
        }
        return String(localized: "Conversation")
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.4)
            transcript
            if isAwaitingConfiguration {
                Divider().opacity(0.4)
                planReviewBanner
            }
            if !isActiveRun {
                Divider().opacity(0.4)
                inputBar
            }
        }
        .background(Color.clear)
        .onAppear {
            if store.selectedConversationID != conversationID || store.snapshot?.id != conversationID {
                store.selectSession(conversationID)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            AdeckAgentIcon(phase: headerPhase, size: 28)
                .frame(width: 28, height: 28)
                .allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 1) {
                Text(displayTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Text(statusText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .allowsHitTesting(false)
            Spacer()
            Button(action: onOpenInAdeckDaemon) {
                HStack(spacing: 4) {
                    AdeckDaemonIcon(size: 12, style: .monochrome)
                    Text(String(localized: "Open Bots"))
                }
                .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(String(localized: "Continue this conversation in Bots"))

            if isActiveRun {
                Button {
                    store.cancelConversationRun(conversationID)
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(String(localized: "Stop this turn"))
            }
            if store.isLauncherNotchTaskTracked(conversationID) {
                Button {
                    AdeckHUDManager.shared.revealAgentTask(id: conversationID)
                } label: {
                    Image(systemName: "menubar.arrow.up.rectangle")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(String(localized: "Show in Agent Island"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .alWindowDragRegion()
    }

    private var planReviewBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "checklist")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(AdeckHighlight.foreground)
            Text(String(localized: "Plan ready for confirmation in Bots"))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
            Button(String(localized: "Open Bots"), action: onOpenInAdeckDaemon)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(AdeckHighlight.accent.opacity(0.08))
    }

    private var statusText: String {
        if isAwaitingConfiguration { return String(localized: "Waiting for confirmation") }
        if isActiveRun { return String(localized: "Thinking…") }
        if isFailed { return String(localized: "Failed") }
        return adeckDaemonSettings.driverSummary
    }

    private var headerPhase: AdeckAgentIcon.Phase {
        if isActiveRun { return .thinking }
        if isFailed { return .failed }
        return .done
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if snapshot == nil, store.loading {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(String(localized: "Loading…"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(visibleMessages) { msg in
                            ALChatBubble(
                                message: msg,
                                baseDirectory: vm.effectiveCwd,
                                onRunCommand: { cmd in
                                    _ = vm.runCommandInLauncherTerminal(cmd)
                                }
                            )
                            .id(msg.id)
                        }
                        ALStreamingChatBubble(
                            streaming: store.streamingBuffer,
                            conversationID: conversationID,
                            isActiveRun: isActiveRun,
                            baseDirectory: vm.effectiveCwd,
                            scrollProxy: proxy,
                            bottomAnchorID: Self.thinkingID
                        )
                        if let errorCode = store.errorCode, !isActiveRun {
                            Text(AdeckDaemonFailure.message(for: errorCode))
                                .font(.system(size: 12))
                                .foregroundStyle(.orange)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Color.clear
                            .frame(height: 1)
                            .id(Self.thinkingID)
                    }
                }
                .padding(14)
            }
            .onChange(of: visibleMessages.count) { _, _ in scrollToBottom(proxy) }
            .onChange(of: visibleMessages.last?.content.count ?? 0) { _, _ in scrollToBottom(proxy) }
            .onChange(of: isActiveRun) { _, _ in scrollToBottom(proxy) }
            .onAppear { scrollToBottom(proxy) }
        }
    }

    private static let thinkingID = "al.chat.thinking"

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        let target: AnyHashable
        if isActiveRun {
            target = Self.thinkingID
        } else if let lastID = visibleMessages.last?.id {
            target = lastID
        } else {
            target = Self.thinkingID
        }
        withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(target, anchor: .bottom) }
    }

    private var inputBar: some View {
        ALChatInputField(placeholder: String(localized: "Reply to continue…")) { text in
            vm.sendFollowUp(conversationID: conversationID, text: text)
        }
        .frame(height: 22)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.10), lineWidth: 0.75)
        )
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// Shared adaptive surface palette for AgenticLauncher chat bubbles so the
/// opaque `WincInlineMarkdownView` canvas matches the enclosing rounded bubble
/// pixel-for-pixel in sRGB with no visible inner rectangle seam.
private enum ALChatBubblePalette {
    static func assistantBackgroundRGB(isDark: Bool) -> UInt32 {
        isDark ? 0x2B2E36 : 0xF3F4F6
    }

    static func assistantBackgroundColor(isDark: Bool) -> Color {
        let rgb = assistantBackgroundRGB(isDark: isDark)
        return Color(
            .sRGB,
            red: Double((rgb >> 16) & 0xFF) / 255.0,
            green: Double((rgb >> 8) & 0xFF) / 255.0,
            blue: Double(rgb & 0xFF) / 255.0,
            opacity: 1.0
        )
    }

    static func assistantBorderColor(isDark: Bool) -> Color {
        isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)
    }
}

/// Isolated streaming assistant bubble for AgenticLauncher chat previews.
private struct ALStreamingChatBubble: View {
    @ObservedObject var streaming: AdeckDaemonStreamingBuffer
    let conversationID: String
    let isActiveRun: Bool
    var baseDirectory: String?
    let scrollProxy: ScrollViewProxy
    let bottomAnchorID: String
    @Environment(\.colorScheme) private var colorScheme

    private var streamedText: String {
        streaming.displayedText(for: conversationID)
    }

    private var isSlotStreaming: Bool {
        streaming.isStreaming(conversationID: conversationID)
    }

    var body: some View {
        Group {
            if !streamedText.isEmpty {
                let isDark = colorScheme == .dark
                HStack(spacing: 0) {
                    WincInlineMarkdownView(
                        markdown: streamedText,
                        copyableMarkdown: streamedText,
                        baseDirectory: baseDirectory,
                        isDark: isDark,
                        backgroundRGB: ALChatBubblePalette.assistantBackgroundRGB(isDark: isDark),
                        fontSize: 13.0,
                        searchQuery: "",
                        searchOptions: .init(),
                        onHostAction: { action in
                            AgentMarkdownHostActions.handle(action, workingDirectory: baseDirectory)
                        }
                    )
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(ALChatBubblePalette.assistantBackgroundColor(isDark: isDark))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(ALChatBubblePalette.assistantBorderColor(isDark: isDark), lineWidth: 0.5)
                    )
                    .contextMenu {
                        Button {
                            QPPaster.copyText(streamedText)
                        } label: {
                            Label("Copy Message", systemImage: "doc.on.doc")
                        }
                    }
                    Spacer(minLength: 44)
                }
            } else if isSlotStreaming || isActiveRun {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(streaming.statusText(for: conversationID) ?? String(localized: "Thinking…"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onChange(of: streaming.renderRevision(for: conversationID)) { _, _ in
            scrollProxy.scrollTo(bottomAnchorID, anchor: .bottom)
        }
    }
}

/// A single chat message bubble (user right-aligned, assistant left-aligned
/// rendered via Winc Markdown with one-click "Run in Terminal" shell actions).
private struct ALChatBubble: View {
    let message: AdeckDaemonMessage
    var baseDirectory: String?
    var onRunCommand: ((String) -> Void)?
    @Environment(\.colorScheme) private var colorScheme
    private var isUser: Bool { message.role == .user }

    var body: some View {
        HStack(spacing: 0) {
            if isUser { Spacer(minLength: 44) }
            if isUser {
                Text(message.content)
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(AdeckHighlight.solidFill)
                    )
                    .foregroundStyle(Color.white)
                    .contextMenu {
                        Button {
                            QPPaster.copyText(message.content)
                        } label: {
                            Label("Copy Message", systemImage: "doc.on.doc")
                        }
                    }
            } else {
                let shellCommands = ALMarkdownCodeBlocks.extractShellCommands(from: message.content)
                let isDark = colorScheme == .dark
                VStack(alignment: .leading, spacing: 8) {
                    AsyncLinkedWincMarkdownView(
                        rawMarkdown: message.content,
                        copyableMarkdown: message.content,
                        baseDirectory: baseDirectory,
                        isDark: isDark,
                        backgroundRGB: ALChatBubblePalette.assistantBackgroundRGB(isDark: isDark),
                        fontSize: 13.0,
                        searchQuery: "",
                        searchOptions: .init(),
                        onHostAction: { action in
                            AgentMarkdownHostActions.handle(action, workingDirectory: baseDirectory)
                        }
                    )
                    if !shellCommands.isEmpty, let onRunCommand {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(shellCommands.prefix(4).enumerated()), id: \.offset) { _, cmd in
                                HStack(spacing: 6) {
                                    Button {
                                        onRunCommand(cmd)
                                    } label: {
                                        Label(
                                            String(localized: "Run in Terminal"),
                                            systemImage: "play.fill"
                                        )
                                        .font(.system(size: 11, weight: .semibold))
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.mini)

                                    Text(cmd.replacingOccurrences(of: "\n", with: " ; "))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(ALChatBubblePalette.assistantBackgroundColor(isDark: isDark))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(ALChatBubblePalette.assistantBorderColor(isDark: isDark), lineWidth: 0.5)
                )
                .contextMenu {
                    Button {
                        QPPaster.copyText(message.content)
                    } label: {
                        Label("Copy Message", systemImage: "doc.on.doc")
                    }
                    if let firstCmd = shellCommands.first, let onRunCommand {
                        Button {
                            onRunCommand(firstCmd)
                        } label: {
                            Label(String(localized: "Run in Terminal"), systemImage: "terminal")
                        }
                    }
                }
            }
            if !isUser { Spacer(minLength: 44) }
        }
    }
}

/// Single-line chat input that submits on Return or Command+Return and auto-focuses on appear.
private struct ALChatInputField: NSViewRepresentable {
    let placeholder: String
    let onSubmit: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSubmit: onSubmit) }

    func makeNSView(context: Context) -> NSTextField {
        let field = ALChatNSTextField()
        field.placeholderString = placeholder
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13.5)
        field.usesSingleLineMode = false
        field.lineBreakMode = .byWordWrapping
        field.delegate = context.coordinator
        field.onCommandEnter = { [weak coordinator = context.coordinator, weak field] in
            guard let coordinator, let field else { return false }
            guard let editor = field.currentEditor() as? NSTextView, !editor.hasMarkedText() else {
                return false
            }
            let text = editor.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                coordinator.onSubmit(text)
                editor.string = ""
                field.stringValue = ""
            }
            return true
        }
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.onSubmit = onSubmit
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var onSubmit: (String) -> Void
        init(onSubmit: @escaping (String) -> Void) { self.onSubmit = onSubmit }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                    return true
                }
                let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    onSubmit(text)
                    textView.string = ""
                }
                return true
            }
            return false
        }
    }
}

final class ALChatNSTextField: NSTextField {
    var onCommandEnter: (() -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if CommandEnterShortcut.matches(event), onCommandEnter?() == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
