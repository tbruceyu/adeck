import Foundation
import Cocoa
import SwiftUI
import Combine
import GhosttyKit
import AdeckHUD

/// A classic, tabbed terminal experience.
class TerminalController: BaseTerminalController, TabGroupCloseCoordinator.Controller,
    TerminalTabNavigationHandling {
    private static let pendingRestorationControllers = PendingRestorationControllerRetainer()

    override var windowNibName: NSNib.Name? {
        let defaultValue = "Terminal"

        guard let appDelegate = NSApp.delegate as? AppDelegate else { return defaultValue }
        let config = appDelegate.ghostty.config

        // If we have no window decorations, there's no reason to do anything but
        // the default titlebar (because there will be no titlebar).
        if !config.windowDecorations {
            return defaultValue
        }

        let nib = switch config.macosTitlebarStyle {
        case .native: "Terminal"
        case .hidden: "TerminalHiddenTitlebar"
        case .transparent: "TerminalTransparentTitlebar"
        case .tabs:
#if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                "TerminalTabsTitlebarTahoe"
            } else {
                "TerminalTabsTitlebarVentura"
            }
#else
            "TerminalTabsTitlebarVentura"
#endif
        }

        return nib
    }

    /// This is set to true when we care about frame changes. This is a small optimization since
    /// this controller registers a listener for ALL frame change notifications and this lets us bail
    /// early if we don't care.
    private var tabListenForFrame: Bool = false

    /// This is the hash value of the last tabGroup.windows array. We use this to detect order
    /// changes in the list.
    private var tabWindowsHash: Int = 0

    /// The initial window presentation is deferred by one runloop turn in a few places so
    /// AppKit can settle tab/window state first. Close actions must cancel it to avoid
    /// re-showing a tab/window that was already closed.
    private var pendingInitialPresentation: DispatchWorkItem?

    /// This is set to false by init if the window managed by this controller should not be restorable.
    /// For example, terminals executing custom scripts are not restorable. Read by
    /// `SessionPersistence` to decide which windows to persist.
    private(set) var restorable: Bool = true

    /// The configuration derived from the Ghostty config so we don't need to rely on references.
    private(set) var derivedConfig: DerivedConfig

    /// The notification cancellable for focused surface property changes.
    private var surfaceAppearanceCancellables: Set<AnyCancellable> = []

    /// Drives the Chrome-style vertical tab rail (`macos-window-tabs = left`).
    /// Created once the window exists and observes this window's tab group.
    private(set) var tabsModel: WindowTabsModel?

    /// Pure AppKit 3-column workspace host view installed inside `TerminalViewContainer`.
    /// Weak because `window.contentView` (`TerminalViewContainer`) strongly owns
    /// the host view, while the host view strongly owns `self` until `teardown()`.
    private(set) weak var workspaceHostView: TerminalWorkspaceHostView?

    /// Owns the in-window top tool tabs (File Preview, Git Diff/Log/Conflicts,
    /// Agent Session Detail/History, Token Usage) rendered directly above the
    /// terminal canvas inside this window.
    private let toolDeck = EmbeddedToolTabDeck()

    override var embeddedToolDeck: EmbeddedToolTabDeck {
        toolDeck
    }

    override var isTerminalCoveredByToolTab: Bool {
        !toolDeck.isTerminalVisible
            || visualAgentPresentation != nil
            || AdeckDaemonRailWorkspaceStore.shared.isPresentingGraphicalOnly(for: window)
    }

    private var visualAgentLaunchScheduler: VisualAgentLaunchScheduler?

    func replaceVisualAgentLaunchScheduler(_ scheduler: VisualAgentLaunchScheduler?) {
        visualAgentLaunchScheduler?.cancel()
        visualAgentLaunchScheduler = scheduler
    }

    func isActiveVisualAgentLaunchScheduler(_ scheduler: VisualAgentLaunchScheduler) -> Bool {
        visualAgentLaunchScheduler === scheduler
    }

    override func notifyVisualAgentPresentationDidChange() {
        (window as? TerminalWindow)?.syncWindowTitleAppearance()
        relabelTabs()
        rebuildSiblingTabModels()
    }

    /// Handles the header `×` button on Visual Agent views using `VisualAgentClosePolicy`:
    /// closes the entire tab for unbound creation canvases or visual tabs whose terminal
    /// has never been revealed, and returns to the terminal canvas otherwise.
    func handleVisualAgentHeaderClose() {
        switch VisualAgentClosePolicy.headerCloseDisposition(
            for: visualAgentPresentation,
            hasRevealedTerminalCanvas: hasRevealedTerminalCanvas
        ) {
        case .closeTab:
            closeTab(nil)
        case .returnToTerminal:
            showTerminalCanvas()
        }
    }

    /// Opaque restoration state retained until this native tab is selected.
    private var pendingRestorationState: SessionPersistence.PersistedTabState?
    private var pendingRestorationWindowTitle: String?

    override var deferredWindowTitle: String? {
        pendingRestorationState == nil ? nil : pendingRestorationWindowTitle
    }

    var deferredSurfaceMetadata: [SessionPersistence.PersistedTabState.SurfaceMetadata] {
        pendingRestorationState?.surfaceMetadata ?? []
    }

    var deferredWorkingDirectory: String? {
        pendingRestorationState?.workingDirectory
    }

    private var pendingRestorationActivationEnabled = false
    private var pendingRestorationAllowsAutoResumeAgents = false
    private var pendingRestorationRequestID: UUID?
    private var isBackgroundMaterializing = false
    private(set) var pendingRestorationTask: Task<Void, Never>?

    var hasDeferredSurfaces: Bool { pendingRestorationState != nil }
    private(set) var isHibernated: Bool = false

    private var canContinuePendingRestoration: Bool {
        guard !isClosingWindow, pendingRestorationState != nil, let window else { return false }
        return window.tabGroup?.selectedWindow == nil || window.tabGroup?.selectedWindow === window
    }

    private var canContinueBackgroundRestoration: Bool {
        !isClosingWindow && pendingRestorationState != nil && window != nil
    }

    override var titleMetadataSurfaceIDs: [UUID] {
        pendingRestorationState?.surfaceIDs ?? super.titleMetadataSurfaceIDs
    }

    var hasPersistableSession: Bool {
        pendingRestorationState != nil || surfaceTree.root != nil
    }

    var persistedTabState: SessionPersistence.PersistedTabState {
        guard let pendingRestorationState else { return .init(live: self) }
        return pendingRestorationState.mergingMutableMetadata(
            titleOverride: titleOverride,
            tabColor: (window as? TerminalWindow)?.tabColor ?? .none,
            rightSidebarSelectedModule: rightSidebarSelectedModule)
            .mergingSavedAgentSessionHints {
                AdeckHUDManager.shared.restoredSession(forSurfaceId: $0)
            }
    }

    /// KVO observation that keeps the native tab bar hidden while the vertical
    /// rail is active (the system re-shows it whenever tabs change).
    private var tabBarVisibleObservation: NSKeyValueObservation?
    private weak var observedTabGroup: NSWindowTabGroup?

    init(_ ghostty: Ghostty.App,
         withBaseConfig base: Ghostty.SurfaceConfiguration? = nil,
         withSurfaceTree tree: SplitTree<Ghostty.SurfaceView>? = nil,
         parent: NSWindow? = nil,
         initialVisualAgentPresentation: TerminalVisualAgentPresentation? = nil
    ) {
        // The window we manage is not restorable if we've specified a command
        // to execute. We do this because the restored window is meaningless at the
        // time of writing this: it'd just restore to a shell in that directory.
        self.restorable = (base?.command ?? "") == ""

        // Setup our initial derived config based on the current app config
        self.derivedConfig = DerivedConfig(ghostty.config)

        super.init(ghostty, baseConfig: base, surfaceTree: tree)
        if let initialVisualAgentPresentation {
            self.hasRevealedTerminalCanvas = false
            self.visualAgentPresentation = initialVisualAgentPresentation
        }
        self.toolDeck.controller = self
        useGlobalRightSidebarVisibility()

        // Setup our notifications for behaviors
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(onToggleFullscreen),
            name: Ghostty.Notification.ghosttyToggleFullscreen,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(onMoveTab),
            name: .ghosttyMoveTab,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(onGotoTab),
            name: Ghostty.Notification.ghosttyGotoTab,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(onCloseTab),
            name: .ghosttyCloseTab,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(onCloseOtherTabs),
            name: .ghosttyCloseOtherTabs,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(onCloseTabsOnTheRight),
            name: .ghosttyCloseTabsOnTheRight,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(onResetWindowSize),
            name: .ghosttyResetWindowSize,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(ghosttyConfigDidChange(_:)),
            name: .ghosttyConfigDidChange,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(onFrameDidChange),
            name: NSView.frameDidChangeNotification,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(onCloseWindow),
            name: .ghosttyCloseWindow,
            object: nil
        )
    }

    /// Configure a restored tab without decoding its surface tree or creating a PTY.
    func configurePendingRestoration(
        _ state: SessionPersistence.PersistedTabState,
        cachedTitle: String,
        allowAutoResumeAgents: Bool = false
    ) {
        cancelPendingRestoration()
        pendingRestorationState = allowAutoResumeAgents
            ? state
            : state.clearingLiveRunningAgentFlags()
        pendingRestorationAllowsAutoResumeAgents = allowAutoResumeAgents
        pendingRestorationWindowTitle = cachedTitle
        titleOverride = state.titleOverride
        rightSidebarSelectedModule = state.rightSidebarSelectedModule

        guard let window else { return }
        Self.pendingRestorationControllers.retain(self, for: window)
        window.title = cachedTitle
        if let tabColor = state.tabColor {
            (window as? TerminalWindow)?.tabColor = tabColor
        }
    }

    /// Enable activation after native tab groups have been fully assembled.
    func enablePendingRestorationActivation() {
        pendingRestorationActivationEnabled = true
    }

    /// Select and paint the placeholder before doing any restoration work.
    func activatePendingRestorationIfNeeded() {
        guard !terminalIsRestoring, pendingRestorationActivationEnabled,
              canContinuePendingRestoration else { return }
        terminalIsRestoring = true
    }

    override func restorationPlaceholderDidAppear() {
        guard terminalIsRestoring, pendingRestorationTask == nil,
              canContinuePendingRestoration, let app = ghostty.app else { return }
        let savedState = persistedTabState
        let allowAutoResume = pendingRestorationAllowsAutoResumeAgents || isHibernated
        let requestID = UUID()
        pendingRestorationRequestID = requestID
        pendingRestorationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.pendingRestorationRequestID == requestID {
                    self.pendingRestorationRequestID = nil
                    self.pendingRestorationTask = nil
                    self.terminalIsRestoring = false
                    if self.pendingRestorationState == nil, let window = self.window {
                        Self.pendingRestorationControllers.release(for: window)
                    }
                }
            }
            do {
                let state: TerminalRestorableState
                if let payload = savedState.deferredPayload {
                    let preparation = Task.detached(priority: .userInitiated) {
                        try PreparedTerminalTabRestoration(payload: payload)
                    }
                    let prepared = try await withTaskCancellationHandler {
                        try await preparation.value
                    } onCancel: {
                        preparation.cancel()
                    }
                    var views: [String: Ghostty.SurfaceView] = [:]
                    for snapshot in prepared.surfaces {
                        // Let AppKit finish painting and processing events before creating each pane.
                        await Self.nextRestorationPresentationCycle()
                        try Task.checkCancellation()
                        guard self.canContinuePendingRestoration,
                              self.pendingRestorationRequestID == requestID else { return }
                        views[snapshot.uuidString] = Ghostty.SurfaceView(
                            app,
                            restoring: snapshot,
                            allowAutoResume: allowAutoResume
                        )
                    }
                    state = try prepared.materialize(using: views)
                } else {
                    await Self.nextRestorationPresentationCycle()
                    state = try savedState.materialize()
                }
                try Task.checkCancellation()
                guard self.canContinuePendingRestoration,
                      self.pendingRestorationRequestID == requestID else { return }
                guard !state.surfaceTree.isEmpty else { throw TerminalRestoreError.stateDecodeFailed }

                self.surfaceTree = state.surfaceTree
                self.pendingRestorationState = nil
                self.pendingRestorationAllowsAutoResumeAgents = false
                self.isHibernated = false
                AgentHibernationController.shared.refreshHibernatedCount()
                // Mutable tab metadata was installed when the placeholder was configured.
                // Do not overwrite a rename, color, or sidebar change made during preparation.
                let focused = state.focusedSurface.flatMap { id in
                    self.surfaceTree.first { $0.id.uuidString == id }
                } ?? self.surfaceTree.first
                if let focused { self.restoreFocusedSurface(focused) }
                if let mode = state.effectiveFullscreenMode, mode != .native {
                    self.toggleFullscreen(mode: mode)
                }
                self.relabelTabs()
                self.rebuildSiblingTabModels()
            } catch is CancellationError {
                // Keep the opaque saved state so the user can select this tab again later.
            } catch {
                await Self.nextRestorationPresentationCycle()
                guard !Task.isCancelled, self.canContinuePendingRestoration,
                      self.pendingRestorationRequestID == requestID else { return }
                SessionPersistence.logger.error("failed to materialize restored tab: \(error.localizedDescription, privacy: .public)")
                let surface = Ghostty.SurfaceView(app)
                self.surfaceTree = .init(view: surface)
                self.pendingRestorationState = nil
                self.pendingRestorationAllowsAutoResumeAgents = false
                self.isHibernated = false
                AgentHibernationController.shared.refreshHibernatedCount()
                self.restoreFocusedSurface(surface)
                self.relabelTabs()
                self.rebuildSiblingTabModels()
            }
        }
    }

    private static func nextRestorationPresentationCycle() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            // Run after AppKit/Core Animation's before-waiting work, without timers or polling.
            let observer = CFRunLoopObserverCreateWithHandler(
                kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max
            ) { _, _ in continuation.resume() }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, CFRunLoopMode.commonModes)
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    /// Eagerly materialize a deferred background tab that had a live running
    /// coding agent at save time without stealing window/tab focus.
    func materializePendingRestorationInBackground() {
        guard pendingRestorationTask == nil,
              canContinueBackgroundRestoration,
              let app = ghostty.app else { return }
        let savedState = persistedTabState
        let allowAutoResume = pendingRestorationAllowsAutoResumeAgents || isHibernated
        let requestID = UUID()
        pendingRestorationRequestID = requestID
        isBackgroundMaterializing = true
        pendingRestorationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.pendingRestorationRequestID == requestID {
                    self.pendingRestorationRequestID = nil
                    self.pendingRestorationTask = nil
                    self.isBackgroundMaterializing = false
                    self.terminalIsRestoring = false
                    if self.pendingRestorationState == nil, let window = self.window {
                        Self.pendingRestorationControllers.release(for: window)
                    }
                }
            }
            do {
                let state: TerminalRestorableState
                let defaultBounds: NSRect = {
                    if let rect = self.window?.contentLayoutRect, rect.width > 100, rect.height > 100 {
                        return NSRect(origin: .zero, size: rect.size)
                    }
                    return NSRect(x: 0, y: 0, width: 960, height: 640)
                }()
                if let payload = savedState.deferredPayload {
                    let preparation = Task.detached(priority: .utility) {
                        try PreparedTerminalTabRestoration(payload: payload)
                    }
                    let prepared = try await withTaskCancellationHandler {
                        try await preparation.value
                    } onCancel: {
                        preparation.cancel()
                    }
                    var views: [String: Ghostty.SurfaceView] = [:]
                    for snapshot in prepared.surfaces {
                        await Self.nextRestorationPresentationCycle()
                        try Task.checkCancellation()
                        guard self.canContinueBackgroundRestoration,
                              self.pendingRestorationRequestID == requestID else { return }
                        let view = Ghostty.SurfaceView(
                            app,
                            restoring: snapshot,
                            allowAutoResume: allowAutoResume
                        )
                        view.frame = defaultBounds
                        view.sizeDidChange(defaultBounds.size)
                        views[snapshot.uuidString] = view
                    }
                    state = try prepared.materialize(using: views)
                } else {
                    await Self.nextRestorationPresentationCycle()
                    state = try savedState.materialize()
                }
                try Task.checkCancellation()
                guard self.canContinueBackgroundRestoration,
                      self.pendingRestorationRequestID == requestID else { return }
                guard !state.surfaceTree.isEmpty else { throw TerminalRestoreError.stateDecodeFailed }

                self.surfaceTree = state.surfaceTree
                self.pendingRestorationState = nil
                self.pendingRestorationAllowsAutoResumeAgents = false
                self.isHibernated = false
                AgentHibernationController.shared.refreshHibernatedCount()
                let focused = state.focusedSurface.flatMap { id in
                    self.surfaceTree.first { $0.id.uuidString == id }
                } ?? self.surfaceTree.first
                if let focused {
                    if self.window?.tabGroup?.selectedWindow === self.window {
                        self.restoreFocusedSurface(focused)
                    } else {
                        self.focusedSurface = focused
                    }
                }
                self.relabelTabs()
                self.rebuildSiblingTabModels()
            } catch is CancellationError {
                // Keep deferred payload so selecting the tab can retry later.
            } catch {
                SessionPersistence.logger.error(
                    "failed to background-materialize live-agent tab: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    override func restorationPlaceholderDidDisappear() {
        if hasDeferredSurfaces && !canContinuePendingRestoration && !isBackgroundMaterializing {
            cancelPendingRestoration()
        }
    }

    func cancelPendingRestoration() {
        guard pendingRestorationTask != nil || terminalIsRestoring else { return }
        pendingRestorationTask?.cancel()
        pendingRestorationTask = nil
        pendingRestorationRequestID = nil
        isBackgroundMaterializing = false
        terminalIsRestoring = false
    }

    /// Hibernates an idle background agent tab by encoding its restorable
    /// snapshot into an opaque deferred payload (preserving resumable agent
    /// metadata so `AgentAutoResumeScheduler` resumes seamlessly on wake) and
    /// releasing its live PTY surfaces to reclaim memory.
    @discardableResult
    func hibernateForMemorySavings() -> Bool {
        guard restorable,
              !isClosingWindow,
              !isHibernated,
              pendingRestorationState == nil,
              !surfaceTree.isEmpty else { return false }

        let restorableState = TerminalRestorableState(from: self)
        guard let encoded = try? JSONEncoder().encode(restorableState),
              let payloadState = try? JSONDecoder().decode(
                  SessionPersistence.PersistedTabState.self,
                  from: encoded
              ) else { return false }

        let windowTitle = window?.title ?? ""
        let surfaceTitle = focusedSurface?.title ?? ""
        let cachedTitle: String
        if let titleOverride, !titleOverride.isEmpty {
            cachedTitle = titleOverride
        } else if !windowTitle.isEmpty {
            cachedTitle = windowTitle
        } else if !surfaceTitle.isEmpty {
            cachedTitle = surfaceTitle
        } else {
            cachedTitle = "👻"
        }

        let merged = payloadState.mergingSavedAgentSessionHints { surfaceID in
            AdeckHUDManager.shared.restoredSession(forSurfaceId: surfaceID)
        }
        configurePendingRestoration(
            merged,
            cachedTitle: cachedTitle,
            allowAutoResumeAgents: true
        )
        enablePendingRestorationActivation()
        isHibernated = true
        focusedSurface = nil
        surfaceTree = .init()
        selectSiblingTabIfSelectedForHibernation()
        relabelTabs()
        rebuildSiblingTabModels()
        let saveState = ghostty.config.sessionRestore ? ghostty.config.windowSaveState : "never"
        SessionPersistence.scheduleSave { saveState }
        return true
    }

    private func selectSiblingTabIfSelectedForHibernation() {
        guard let window,
              let tabGroup = window.tabGroup,
              tabGroup.selectedWindow === window else { return }
        let candidates = tabGroup.windows.filter { $0 !== window }
        let preferred = candidates.first(where: {
            let ctrl = $0.windowController as? TerminalController
            return ctrl?.isHibernated != true && ctrl?.hasDeferredSurfaces != true
        }) ?? candidates.first
        if let preferred {
            let preferredController = preferred.windowController as? BaseTerminalController
            preferredController?.markPendingExplicitTabSwitchFocus()
            tabGroup.selectedWindow = preferred
            preferred.makeKeyAndOrderFront(nil)
            preferredController?.focusTerminalForTabSwitch(in: preferred)
        }
    }

    private func rebuildSiblingTabModels() {
        // Because all tabs in a group share one TabGroupTabsStore, rebuilding our
        // model once updates the shared store for the entire group.
        tabsModel?.rebuild()
    }

    /// Wakes a hibernated tab immediately, restoring its terminal surface and
    /// triggering automatic agent session resume.
    func wakeHibernatedTab() {
        guard isHibernated || hasDeferredSurfaces else { return }
        if window?.tabGroup?.selectedWindow === window {
            activatePendingRestorationIfNeeded()
        } else {
            materializePendingRestorationInBackground()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported for this view")
    }

    deinit {
        // Remove all of our notificationcenter subscriptions
        let center = NotificationCenter.default
        center.removeObserver(self)

        // Tear down the vertical tab rail's tab-bar visibility observation.
        tabBarVisibleObservation?.invalidate()
    }

    private func cancelPendingInitialPresentation() {
        pendingInitialPresentation?.cancel()
        pendingInitialPresentation = nil
    }

    private func scheduleInitialPresentation(_ block: @escaping () -> Void) {
        cancelPendingInitialPresentation()

        var scheduledWorkItem: DispatchWorkItem?
        scheduledWorkItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            defer { self.pendingInitialPresentation = nil }
            guard pendingInitialPresentation?.isCancelled == false else { return }
            block()
        }

        let workItem = scheduledWorkItem!
        pendingInitialPresentation = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    // MARK: Base Controller Overrides

    override func surfaceTreeDidChange(from: SplitTree<Ghostty.SurfaceView>, to: SplitTree<Ghostty.SurfaceView>) {
        super.surfaceTreeDidChange(from: from, to: to)

        // Whenever our surface tree changes in any way (new split, close split, etc.)
        // we want to invalidate our state.
        invalidateRestorableState()

        // Update our zoom state
        if let window = window as? TerminalWindow {
            window.surfaceIsZoomed = to.isZoomed
        }

        // Close only when the last live surface is genuinely removed. Both lazy
        // restoration and agent hibernation hold an empty surface tree alongside
        // deferred restoration state; closing that window would destroy the tab
        // from the sidebar and lose the hibernated session.
        if Self.shouldCloseWindowAfterSurfaceTreeChange(
            fromWasEmpty: from.isEmpty,
            toIsEmpty: to.isEmpty,
            isClosingWindow: isClosingWindow,
            isHibernated: isHibernated,
            hasDeferredSurfaces: hasDeferredSurfaces
        ) {
            self.window?.close()
        }
    }

    static func shouldCloseWindowAfterSurfaceTreeChange(
        fromWasEmpty: Bool,
        toIsEmpty: Bool,
        isClosingWindow: Bool,
        isHibernated: Bool,
        hasDeferredSurfaces: Bool
    ) -> Bool {
        !fromWasEmpty && toIsEmpty && !isClosingWindow && !isHibernated && !hasDeferredSurfaces
    }

    override func replaceSurfaceTree(
        _ newTree: SplitTree<Ghostty.SurfaceView>,
        moveFocusTo newView: Ghostty.SurfaceView? = nil,
        moveFocusFrom oldView: Ghostty.SurfaceView? = nil,
        undoAction: String? = nil
    ) {
        // We have a special case if our tree is empty to close our tab immediately.
        // This makes it so that undo is handled properly.
        if newTree.isEmpty {
            closeTabImmediately()
            return
        }

        super.replaceSurfaceTree(
            newTree,
            moveFocusTo: newView,
            moveFocusFrom: oldView,
            undoAction: undoAction)
    }

    // MARK: Terminal Creation

    /// Returns all the available terminal controllers present in the app currently.
    static var all: [TerminalController] {
        return NSApplication.shared.windows.compactMap { window in
            guard window.contentView != nil else { return nil }
            guard let controller = window.windowController as? TerminalController else { return nil }
            guard !controller.isClosingWindow else { return nil }
            guard controller.surfaceTree.root != nil else { return nil }
            return controller
        }
    }

    // Keep track of the last point that our window was launched at so that new
    // windows "cascade" over each other and don't just launch directly on top
    // of each other.
    private static var lastCascadePoint = NSPoint(x: 0, y: 0)

    private static func applyCascade(to window: NSWindow, hasFixedPos: Bool) {
        if hasFixedPos { return }

        if all.count > 1 {
            lastCascadePoint = window.cascadeTopLeft(from: lastCascadePoint)
        } else {
            // We assume the window frame is already correct at this point,
            // so we pass .zero to let cascade use the current frame position.
            lastCascadePoint = window.cascadeTopLeft(from: .zero)
        }
    }

    // The preferred parent terminal controller.
    static var preferredParent: TerminalController? {
        all.first {
            $0.window?.isMainWindow ?? false
        } ?? lastMain ?? all.last
    }

    /// Returns a normal terminal tab parent whose tab group already contains the
    /// requested working directory. Directory groups in the vertical rail are
    /// derived from each tab's focused surface, so joining the matching native
    /// tab group is enough to place a new terminal in the expected group.
    static func parent(forWorkingDirectory cwd: String) -> TerminalController? {
        let target = normalizedWorkingDirectory(cwd)
        let controllers = all
        let preferred = preferredParent

        func matches(_ controller: TerminalController) -> Bool {
            let path = controller.focusedSurface?.effectivePwd
                ?? controller.surfaceTree.first?.effectivePwd
            guard let path else { return false }
            return normalizedWorkingDirectory(path) == target
        }

        if let preferred,
           let windows = preferred.window?.tabGroup?.windows,
           let match = windows.lazy.compactMap({ $0.windowController as? TerminalController })
               .first(where: matches) {
            return match
        }
        return controllers.first(where: matches) ?? preferred
    }

    private static func normalizedWorkingDirectory(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    // The last controller to be main. We use this when paired with "preferredParent"
    // to find the preferred window to attach new tabs, perform actions, etc. We
    // always prefer the main window but if there isn't any (because we're triggered
    // by something like an App Intent) then we prefer the most previous main.
    static private(set) weak var lastMain: TerminalController?

    /// The "new window" action.
    static func newWindow(
        _ ghostty: Ghostty.App,
        withBaseConfig baseConfig: Ghostty.SurfaceConfiguration? = nil,
        withParent explicitParent: NSWindow? = nil,
        initialVisualAgentPresentation: TerminalVisualAgentPresentation? = nil
    ) -> TerminalController {
        let c = TerminalController.init(
            ghostty,
            withBaseConfig: baseConfig,
            initialVisualAgentPresentation: initialVisualAgentPresentation
        )

        // Get our parent. Our parent is the one explicitly given to us,
        // otherwise the focused terminal, otherwise an arbitrary one.
        let parent: NSWindow? = explicitParent ?? preferredParent?.window
        if let parentController = parent?.windowController as? TerminalController {
            c.isBackgroundOpaque = parentController.isBackgroundOpaque
        }

        if let parent, parent.styleMask.contains(.fullScreen) {
            // If our previous window was fullscreen then we want our new window to
            // be fullscreen. This behavior actually doesn't match the native tabbing
            // behavior of macOS apps where new windows create tabs when in native
            // fullscreen but this is how we've always done it. This matches iTerm2
            // behavior.
            c.toggleFullscreen(mode: .native)
        } else if let fullscreenMode = ghostty.config.windowFullscreen {
            switch fullscreenMode {
            case .native:
                // Native has to be done immediately so that our stylemask contains
                // fullscreen for the logic later in this method.
                c.toggleFullscreen(mode: .native)

            case .nonNative, .nonNativeVisibleMenu, .nonNativePaddedNotch:
                // If we're non-native then we have to do it on a later loop
                // so that the content view is setup.
                DispatchQueue.main.async {
                    c.toggleFullscreen(mode: fullscreenMode)
                }
            }
        }

        c.scheduleInitialPresentation {
            // We're dispatching this async because in some cases AppKit will tab this window,
            // although we have a check in `windowDidLoad` and it works in most cases, but not for AppIntent
            //
            // That weird tabbing behavior only happens in the following cases at the point of writing.
            // - Creating a window via the Shortcuts app for now.
            // - Creating a window via `New Ghostty Window Here` service.
            c.showWindowSafely(self)

            // Only cascade if we aren't fullscreen.
            if let window = c.window {
                if !window.styleMask.contains(.fullScreen) {
                    let hasFixedPos = c.derivedConfig.windowPositionX != nil && c.derivedConfig.windowPositionY != nil
                    // We're dispatching this async because otherwise the lastCascadePoint doesn't
                    // take effect after positioning in `showWindow`. Our best theory is there is
                    // some next-event-loop-tick logic that Cocoa is doing that we need to be after.
                    DispatchQueue.main.async {
                        Self.applyCascade(to: window, hasFixedPos: hasFixedPos)
                    }
                }
            }

            // All new_window actions force our app to be active, so that the new
            // window is focused and visible (skipped in headless unit test host).
            if !AppDelegate.isUnitTestHost() {
                NSApp.activate(ignoringOtherApps: true)
            }
        }

        // Setup our undo
        if let undoManager = c.undoManager {
            undoManager.setActionName("New Window")
            undoManager.registerUndo(
                withTarget: c,
                expiresAfter: c.undoExpiration
            ) { target in
                // Close the window when undoing
                undoManager.disableUndoRegistration {
                    target.closeWindow(nil)
                }

                // Register redo action
                undoManager.registerUndo(
                    withTarget: ghostty,
                    expiresAfter: target.undoExpiration
                ) { ghostty in
                    _ = TerminalController.newWindow(
                        ghostty,
                        withBaseConfig: baseConfig,
                        withParent: explicitParent)
                }
            }
        }

        return c
    }

    /// Create a new window with an existing split tree.
    /// The window will be sized to match the tree's current view bounds if available.
    /// - Parameters:
    ///   - ghostty: The Ghostty app instance.
    ///   - tree: The split tree to use for the new window.
    ///   - position: Optional screen position (top-left corner) for the new window.
    ///               If nil, the window will cascade from the last cascade point.
    static func newWindow(
        _ ghostty: Ghostty.App,
        tree: SplitTree<Ghostty.SurfaceView>,
        position: NSPoint? = nil,
        confirmUndo: Bool = true,
        inheritBackgroundOpacity: Bool? = nil
    ) -> TerminalController {
        // Calculate the target frame based on the tree's view bounds
        // before moving into the new window
        let treeSize: CGSize? = tree.root?.viewBounds()

        let c = TerminalController.init(ghostty, withSurfaceTree: tree)
        if let inheritBackgroundOpacity {
            c.isBackgroundOpaque = inheritBackgroundOpacity
        }

        // Showing window in current event loop works so far with dragging surface into
        // a new window, but remember to defer the cascade when you move it inside
        // `scheduleInitialPresentation` to solve other issues in the future.
        c.showWindowSafely(self)
        c.scheduleInitialPresentation {
            if let window = c.window {
                // If we have a tree size, resize the window's content to match
                if let treeSize, treeSize.width > 0, treeSize.height > 0 {
                    window.setContentSize(treeSize)
                    window.constrainToScreen()
                }

                if !window.styleMask.contains(.fullScreen) {
                    if let position {
                        window.setFrameTopLeftPoint(position)
                        window.constrainToScreen()
                    } else {
                        let hasFixedPos = c.derivedConfig.windowPositionX != nil && c.derivedConfig.windowPositionY != nil
                        Self.applyCascade(to: window, hasFixedPos: hasFixedPos)
                    }
                }
            }
        }

        // Setup our undo
        if let undoManager = c.undoManager {
            undoManager.setActionName("New Window")
            undoManager.registerUndo(
                withTarget: c,
                expiresAfter: c.undoExpiration
            ) { target in
                undoManager.disableUndoRegistration {
                    if confirmUndo {
                        target.closeWindow(nil)
                    } else {
                        target.closeWindowImmediately()
                    }
                }

                undoManager.registerUndo(
                    withTarget: ghostty,
                    expiresAfter: target.undoExpiration
                ) { ghostty in
                    _ = TerminalController.newWindow(
                        ghostty,
                        tree: tree,
                        inheritBackgroundOpacity: inheritBackgroundOpacity
                    )
                }
            }
        }

        return c
    }

    static func newTab(
        _ ghostty: Ghostty.App,
        from parent: NSWindow? = nil,
        withBaseConfig baseConfig: Ghostty.SurfaceConfiguration? = nil,
        initialVisualAgentPresentation: TerminalVisualAgentPresentation? = nil
    ) -> TerminalController? {
        // Making sure that we're dealing with a TerminalController. If not,
        // then we just create a new window.
        guard let parent,
              let parentController = parent.windowController as? TerminalController else {
            return newWindow(
                ghostty,
                withBaseConfig: baseConfig,
                withParent: parent,
                initialVisualAgentPresentation: initialVisualAgentPresentation
            )
        }

        // If our parent is in non-native fullscreen, then new tabs do not work.
        // See: https://github.com/mitchellh/ghostty/issues/392
        if let fullscreenStyle = parentController.fullscreenStyle,
           fullscreenStyle.isFullscreen && !fullscreenStyle.supportsTabs {
            let alert = NSAlert()
            alert.messageText = String(localized: "Cannot Create New Tab")
            alert.informativeText = String(localized: "New tabs are unsupported while in non-native fullscreen. Exit fullscreen and try again.")
            alert.addButton(withTitle: String(localized: "OK"))
            alert.alertStyle = .warning
            alert.beginSheetModal(for: parent)
            return nil
        }

        // Create a new window and add it to the parent
        let controller = TerminalController.init(
            ghostty,
            withBaseConfig: baseConfig,
            initialVisualAgentPresentation: initialVisualAgentPresentation
        )
        controller.rightSidebarSelectedModule = parentController.rightSidebarSelectedModule
        controller.isBackgroundOpaque = parentController.isBackgroundOpaque
        guard let window = controller.window else { return controller }

        // If the parent is miniaturized, then macOS exhibits really strange behaviors
        // so we have to bring it back out.
        if parent.isMiniaturized { parent.deminiaturize(self) }

        // If our parent tab group already has this window, macOS added it and
        // we need to remove it so we can set the correct order in the next line.
        // If we don't do this, macOS gets really confused and the tabbedWindows
        // state becomes incorrect.
        //
        // At the time of writing this code, the only known case this happens
        // is when the "+" button is clicked in the tab bar.
        if let tg = parent.tabGroup,
           tg.windows.firstIndex(of: window) != nil {
            tg.removeWindow(window)
        }

        // If we don't allow tabs then we create a new window instead.
        if window.tabbingMode != .disallowed {
            // Pre-size the new tab window to the parent's frame before joining
            // the tab group so AppKit/SwiftUI lay out at the final dimensions
            // once instead of rendering at nib/default size and jumping.
            if !parent.styleMask.contains(.fullScreen), window.frame != parent.frame {
                window.setFrame(parent.frame, display: false)
            }

            let tabCreated: Bool
            // Add the window to the tab group and show it.
            switch ghostty.config.windowNewTabPosition {
            case "end":
                // If we already have a tab group and we want the new tab to open at the end,
                // then we use the last window in the tab group as the parent.
                if let last = parent.tabGroup?.windows.last {
                    tabCreated = last.addTabbedWindowSafely(window, ordered: .above)
                } else {
                    fallthrough
                }

            case "current": fallthrough
            default:
                tabCreated = parent.addTabbedWindowSafely(window, ordered: .above)
            }
            if tabCreated {
                // Synchronize the native tab bar visibility, shortcut labels,
                // vertical tab rail model, centered titlebar, and SwiftUI
                // layout before ordering the new tab visible so frame 0 does
                // not flash stale chrome or jump after presentation.
                controller.prepareNewTabForPresentation(selectedWindow: window)

                // We set the selectedWindow early here because we want the next window
                // to become first responder as quickly as possible. Usually this is
                // set while `-[NSWindowController showWindow:]` is called, but we're
                // dispatching it to resolve other issues.
                parent.tabGroup?.selectedWindow = window
            }
        }

        // showWindow makes regular windows key and ordered front. AppKit can
        // throw while selecting a tab if its fullscreen stack is inconsistent,
        // so this must cross the Objective-C exception bridge.
        // We don't need to dispatch this because `tabbingMode = .disallowed`
        // for HiddenTitlebarTerminalWindow.
        controller.showWindowSafely(self)

        // Windows with `macos-titlebar-style = hidden` create new windows when the
        // new tab binding is pressed, we should cascade those windows as well.

        // We're dispatching this async because otherwise the lastCascadePoint doesn't
        // take effect after position in `showWindow`. Our best theory is there is some
        // next-event-loop-tick logic that Cocoa is doing that we need to be after.
        controller.scheduleInitialPresentation {
            // Only cascade if we aren't fullscreen and are alone in the tab group.
            if !window.styleMask.contains(.fullScreen) &&
                window.tabGroup?.windows.count ?? 1 == 1 {
                let hasFixedPos = controller.derivedConfig.windowPositionX != nil && controller.derivedConfig.windowPositionY != nil
                Self.applyCascade(to: window, hasFixedPos: hasFixedPos)
            }

            // We also activate our app so that it becomes front. This may be
            // necessary for the dock menu (skipped in headless unit test host).
            if !AppDelegate.isUnitTestHost() {
                NSApp.activate(ignoringOtherApps: true)
            }
        }

        // It takes an event loop cycle until the macOS tabGroup state becomes
        // consistent which causes our tab labeling to be off when the "+" button
        // is used in the tab bar. This fixes that. If we can find a more robust
        // solution we should do that.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            controller.relabelTabs()
        }

        // Setup our undo
        if let undoManager = parentController.undoManager {
            undoManager.setActionName("New Tab")
            undoManager.registerUndo(
                withTarget: controller,
                expiresAfter: controller.undoExpiration
            ) { target in
                // Close the tab when undoing
                undoManager.disableUndoRegistration {
                    target.closeTab(nil)
                }

                // Register redo action
                undoManager.registerUndo(
                    withTarget: ghostty,
                    expiresAfter: target.undoExpiration
                ) { ghostty in
                    _ = TerminalController.newTab(
                        ghostty,
                        from: parent,
                        withBaseConfig: baseConfig)
                }
            }
        }

        return controller
    }

    /// Creates a new tab from an existing surface tree. This is used when a
    /// split pane is dragged out onto the tab rail: the surface already exists,
    /// so we should re-home it into a tab instead of spawning a new shell.
    static func newTab(
        _ ghostty: Ghostty.App,
        from parent: NSWindow? = nil,
        withSurfaceTree tree: SplitTree<Ghostty.SurfaceView>,
        sidebarSelectedModule: SidebarModule? = nil
    ) -> TerminalController? {
        guard let parent,
              let parentController = parent.windowController as? TerminalController else {
            let controller = newWindow(ghostty, tree: tree)
            if let sidebarSelectedModule {
                controller.rightSidebarSelectedModule = sidebarSelectedModule
            }
            return controller
        }

        if let fullscreenStyle = parentController.fullscreenStyle,
           fullscreenStyle.isFullscreen && !fullscreenStyle.supportsTabs {
            let alert = NSAlert()
            alert.messageText = String(localized: "Cannot Create New Tab")
            alert.informativeText = String(localized: "New tabs are unsupported while in non-native fullscreen. Exit fullscreen and try again.")
            alert.addButton(withTitle: String(localized: "OK"))
            alert.alertStyle = .warning
            alert.beginSheetModal(for: parent)
            return nil
        }

        let controller = TerminalController.init(ghostty, withSurfaceTree: tree)
        controller.rightSidebarSelectedModule = sidebarSelectedModule ?? parentController.rightSidebarSelectedModule
        controller.isBackgroundOpaque = parentController.isBackgroundOpaque
        guard let window = controller.window else { return controller }

        if parent.isMiniaturized { parent.deminiaturize(self) }

        if window.tabbingMode != .disallowed {
            if !parent.styleMask.contains(.fullScreen), window.frame != parent.frame {
                window.setFrame(parent.frame, display: false)
            }
            let tabCreated: Bool
            if let last = parent.tabGroup?.windows.last {
                tabCreated = last.addTabbedWindowSafely(window, ordered: .above)
            } else {
                tabCreated = parent.addTabbedWindowSafely(window, ordered: .above)
            }
            if tabCreated {
                controller.prepareNewTabForPresentation(selectedWindow: window)
            }
        }

        controller.scheduleInitialPresentation {
            controller.showWindow(self)
            window.makeKeyAndOrderFront(self)
            if !AppDelegate.isUnitTestHost() {
                NSApp.activate(ignoringOtherApps: true)
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            controller.relabelTabs()
        }

        return controller
    }

    // MARK: - Methods

    @objc private func ghosttyConfigDidChange(_ notification: Notification) {
        // Get our managed configuration object out
        guard let config = notification.userInfo?[
            Notification.Name.GhosttyConfigChangeKey
        ] as? Ghostty.Config else { return }

        // If this is an app-level config update then we update some things.
        if notification.object == nil {
            // Update our derived config
            self.derivedConfig = DerivedConfig(config)
            syncRestoration(config)

            // If we have no surfaces in our window (is that possible?) then we update
            // our window appearance based on the root config. If we have surfaces, we
            // don't call this because focused surface changes will trigger appearance updates.
            if surfaceTree.isEmpty {
                syncAppearance(.init(config))
            }

            // Re-apply vertical tab rail styling (e.g. toggled at runtime via
            // a config reload) and resync the pure AppKit workspace host.
            applyVerticalTabsStyleIfNeeded()
            if let window {
                workspaceHostView?.needsLayout = true
                if window.isKeyWindow || window.tabGroup?.selectedWindow === window {
                    TabGroupChromeCoordinatorRegistry.shared.activate(controller: self, in: window)
                }
            }

            return
        }
        /// Surface-level config will be updated in
        /// ``Ghostty/Ghostty/SurfaceView/derivedConfig`` then
        /// ``TerminalController/focusedSurfaceDidChange(to:)``
    }

    /// Keeps native restoration disabled because Adeck restores sessions itself.
    private func syncRestoration(_ config: Ghostty.Config) {
        guard isWindowLoaded, let window else { return }
        _ = config
        window.isRestorable = false
        window.restorationClass = nil
        window.identifier = nil
    }

    /// Update the accessory view of each tab according to the keyboard
    /// shortcut that activates it (if any). This is called when the key window
    /// changes, when a window is closed, and when tabs are reordered
    /// with the mouse.
    func relabelTabs() {
        // When the vertical left rail is active, the native top tab bar and its
        // per-window `keyEquivalent` labels are hidden; skip the O(N) C FFI loop
        // over all tabbed windows on every tab switch.
        if usesVerticalTabs {
            tabListenForFrame = false
        } else {
            // We only listen for frame changes if we have more than 1 window,
            // otherwise the accessory view doesn't matter.
            tabListenForFrame = window?.tabbedWindows?.count ?? 0 > 1

            if let windows = window?.tabbedWindows as? [TerminalWindow] {
                for (tab, window) in zip(1..., windows) {
                    // We need to clear any windows beyond this because they have had
                    // a keyEquivalent set previously.
                    guard tab <= 9 else {
                        window.keyEquivalent = ""
                        continue
                    }

                    if let equiv = ghostty.config.keyboardShortcut(for: "goto_tab:\(tab)") {
                        window.keyEquivalent = "\(equiv)"
                    } else {
                        window.keyEquivalent = ""
                    }
                }
            }
        }

        // This is the canonical "tabs changed / selection changed" chokepoint
        // (called on new tab, close, reorder, and key-window changes), so we use
        // it to drive the vertical tab rail's tab list. Scope the object to this
        // tabGroup so unrelated window groups skip redundant work.
        NotificationCenter.default.post(name: .ghosttyTabsDidChange, object: window?.tabGroup)

        // Keep the native top tab bar hidden if we're using the vertical rail.
        applyVerticalTabsStyleIfNeeded()
    }

    /// Whether this controller renders the Chrome-style vertical (left) tab rail
    /// instead of the native top tab bar.
    var usesVerticalTabs: Bool {
        ghostty.config.macosWindowTabs == .left
    }

    /// When `macos-window-tabs = left`, hide the native top tab bar so only our
    /// custom vertical rail is shown. Tabbing itself stays enabled (each tab is
    /// still an `NSWindow` in the group), so `Cmd-T`, restoration, etc. keep
    /// working — only the bar's presentation is suppressed.
    ///
    /// The system re-shows the tab bar whenever the tab set changes, so this is
    /// re-applied from `relabelTabs()`, `windowDidBecomeKey`, and a KVO hook on
    /// `isTabBarVisible`.
    func applyVerticalTabsStyleIfNeeded() {
        guard let window else { return }

        // Always observe Tab Overview ("Show All Tabs") so thumbnail cards show
        // full title, directory, CPU, and memory in both vertical and top-tab modes.
        TabOverviewMetricsCoordinator.shared.observe(tabGroup: window.tabGroup)

        guard usesVerticalTabs else {
            // Restore default behavior if we were previously hiding the bar.
            tabBarVisibleObservation?.invalidate()
            tabBarVisibleObservation = nil
            observedTabGroup = nil
            setNativeTabBarHidden(false)
            (window as? TerminalWindow)?.disableVerticalSidebarTitlebarControls()
            return
        }

        (window as? TerminalWindow)?.enableVerticalSidebarTitlebarControls()
        setNativeTabBarHidden(true)

        // Rebind when tabs are merged or detached into another native group.
        if tabBarVisibleObservation == nil || observedTabGroup !== window.tabGroup {
            tabBarVisibleObservation?.invalidate()
            tabBarVisibleObservation = nil
            observedTabGroup = window.tabGroup
            if let tabGroup = window.tabGroup {
                tabBarVisibleObservation = tabGroup.observe(
                    \.isTabBarVisible,
                    options: [.new]
                ) { [weak self, weak tabGroup] _, _ in
                    if Thread.isMainThread,
                       let self, self.usesVerticalTabs,
                       let tabGroup, self.window?.tabGroup === tabGroup {
                        self.setNativeTabBarHidden(true)
                    }
                    DispatchQueue.main.async { [weak self, weak tabGroup] in
                        guard let self, self.usesVerticalTabs,
                              let tabGroup, self.window?.tabGroup === tabGroup else { return }
                        self.setNativeTabBarHidden(true)
                    }
                }
            }
        }
    }

    /// Hide or show the native tab bar for vertical-rail mode.
    ///
    /// The native tab bar is an `NSTitlebarAccessoryViewController`. Hiding the
    /// *controller* (rather than just its `view`, as `isHidden` on the view
    /// would) collapses the height it reserves in the titlebar. This removes the
    /// empty strip that otherwise sits above the terminal content when more than
    /// one tab is open.
    private func setNativeTabBarHidden(_ hidden: Bool) {
        guard let terminalWindow = window as? TerminalWindow else {
            // Fallback for any non-TerminalWindow window class.
            window?.tabBarView?.isHidden = hidden
            return
        }

        for vc in terminalWindow.titlebarAccessoryViewControllers
        where terminalWindow.isTabBar(vc) {
            if vc.view.isHidden != hidden { vc.view.isHidden = hidden }
            if vc.isHidden != hidden { vc.isHidden = hidden }
        }
        if let tabBarView = terminalWindow.tabBarView, tabBarView.isHidden != hidden {
            tabBarView.isHidden = hidden
        }
    }

    private func fixTabBar() {
        // Native top tab bar compositing workaround is unnecessary when the
        // vertical left rail hides the native tab bar; toggling `window.isOpaque`
        // on every tab switch forces a costly WindowServer backing reallocation.
        guard !usesVerticalTabs else { return }
        if let window = window, !window.isOpaque {
            window.isOpaque = true
            window.isOpaque = false
        }
    }

    @objc private func onFrameDidChange(_ notification: NSNotification) {
        // This is a huge hack to set the proper shortcut for tab selection
        // on tab reordering using the mouse. There is no event, delegate, etc.
        // as far as I can tell for when a tab is manually reordered with the
        // mouse in a macOS-native tab group, so the way we detect it is setting
        // the accessoryView "postsFrameChangedNotification" to true, listening
        // for the view frame to change, comparing the windows list, and
        // relabeling the tabs.
        guard tabListenForFrame else { return }
        guard let v = self.window?.tabbedWindows?.hashValue else { return }
        guard tabWindowsHash != v else { return }
        tabWindowsHash = v
        self.relabelTabs()
    }

    override func syncAppearance() {
        // When our focus changes, we update our window appearance based on the
        // currently focused surface.
        guard let focusedSurface else { return }
        syncAppearance(focusedSurface.derivedConfig)
    }

    private func syncAppearance(_ surfaceConfig: Ghostty.SurfaceView.DerivedConfig) {
        // Let our window handle its own appearance
        guard let window = window as? TerminalWindow else { return }

        // Sync our zoom state for splits
        window.surfaceIsZoomed = surfaceTree.isZoomed

        // Set the font for the window and tab titles.
        if let titleFontName = surfaceConfig.windowTitleFontFamily {
            window.titlebarFont = NSFont(name: titleFontName, size: NSFont.systemFontSize)
        } else {
            window.titlebarFont = nil
        }

        // Call this last in case it uses any of the properties above.
        window.syncAppearance(surfaceConfig)
        terminalViewContainer?.ghosttyConfigDidChange(ghostty.config, preferredBackgroundColor: window.preferredBackgroundColor)
    }

    /// Adjusts the given frame for the configured window position.
    func adjustForWindowPosition(frame: NSRect, on screen: NSScreen) -> NSRect {
        guard let x = derivedConfig.windowPositionX else { return frame }
        guard let y = derivedConfig.windowPositionY else { return frame }

        // Convert top-left coordinates to bottom-left origin using our utility extension
        let origin = screen.origin(
            fromTopLeftOffsetX: CGFloat(x),
            offsetY: CGFloat(y),
            windowSize: frame.size)

        // Clamp the origin to ensure the window stays fully visible on screen
        var safeOrigin = origin
        let vf = screen.visibleFrame
        safeOrigin.x = min(max(safeOrigin.x, vf.minX), vf.maxX - frame.width)
        safeOrigin.y = min(max(safeOrigin.y, vf.minY), vf.maxY - frame.height)

        // Return our new origin
        var result = frame
        result.origin = safeOrigin
        return result
    }

    /// This is called anytime a node in the surface tree is being removed.
    override func closeSurface(
        _ node: SplitTree<Ghostty.SurfaceView>.Node,
        withConfirmation: Bool = true
    ) {
        // If this isn't the root then we're dealing with a split closure.
        if surfaceTree.root != node {
            super.closeSurface(node, withConfirmation: withConfirmation)
            return
        }

        // More than 1 window means we have tabs and we're closing a tab
        if window?.tabGroup?.windows.count ?? 0 > 1 {
            if withConfirmation {
                closeTab(nil)
            } else {
                closeTabImmediately()
            }
            return
        }

        // 1 window, closing the window
        if withConfirmation {
            closeWindow(nil)
        } else {
            closeWindowImmediately()
        }
    }

    func closeTabImmediately(registerRedo: Bool = true) {
        guard let window = window else { return }
        guard let tabGroup = window.tabGroup,
                tabGroup.windows.count > 1 else {
            closeWindowImmediately()
            return
        }

        cancelPendingInitialPresentation()

        // Undo
        if let undoManager, let closeState {
            // Register undo action to restore the tab
            undoManager.setActionName("Close Tab")
            undoManager.registerUndo(
                withTarget: ghostty,
                expiresAfter: undoExpiration
            ) { ghostty in
                let newController = TerminalController.restore(
                    ghostty,
                    from: closeState,
                    activate: true)

                if registerRedo {
                    undoManager.registerUndo(
                        withTarget: newController,
                        expiresAfter: newController.undoExpiration
                    ) { target in
                        target.closeTabImmediately()
                    }
                }
            }
        }

        // When closing the currently selected tab in MRU return mode, switch to the
        // most recently visited sibling before `window.close()` so AppKit does not
        // fall back to natural/adjacent order.
        if tabGroup.selectedWindow === window,
           TabNavigationSettings.closeReturnOrder() == .lastVisited,
           let coordinator = TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: window),
           let preferredSibling = coordinator.mostRecentlyVisitedSibling(
               excluding: window,
               in: tabGroup
           ) {
            let wasKey = window.isKeyWindow
            if wasKey {
                (preferredSibling.windowController as? BaseTerminalController)?
                    .markPendingExplicitTabSwitchFocus()
            }
            tabGroup.selectedWindow = preferredSibling
            if wasKey {
                preferredSibling.makeKeyAndOrderFront(nil)
                (preferredSibling.windowController as? BaseTerminalController)?
                    .focusTerminalForTabSwitch(in: preferredSibling)
            }
        }

        window.close()
    }

    private func closeOtherTabsImmediately() {
        guard let window = window else { return }
        guard let tabGroup = window.tabGroup else { return }
        guard tabGroup.windows.count > 1 else { return }

        // Start an undo grouping
        if let undoManager {
            undoManager.beginUndoGrouping()
        }
        defer {
            undoManager?.endUndoGrouping()
        }

        // Iterate through all tabs except the current one.
        for window in tabGroup.windows where window != self.window {
            // We ignore any non-terminal tabs. They don't currently exist and we can't
            // properly undo them anyways so I'd rather ignore them and get a bug report
            // later if and when we introduce non-terminal tabs.
            if let controller = window.windowController as? TerminalController {
                // We must not register a redo, because it messes with our own redo
                // that we register later.
                controller.closeTabImmediately(registerRedo: false)
            }
        }

        if let undoManager {
            undoManager.setActionName("Close Other Tabs")

            // We need to register an undo that refocuses this window. Otherwise, the
            // undo operation above for each tab will steal focus.
            undoManager.registerUndo(
                withTarget: self,
                expiresAfter: undoExpiration
            ) { target in
                DispatchQueue.main.async {
                    target.window?.makeKeyAndOrderFront(nil)
                }

                // Register redo action
                undoManager.registerUndo(
                    withTarget: target,
                    expiresAfter: target.undoExpiration
                ) { target in
                    target.closeOtherTabsImmediately()
                }
            }
        }
    }

    private func closeTabsOnTheRightImmediately() {
        guard let window = window else { return }
        guard let tabGroup = window.tabGroup else { return }
        guard let currentIndex = tabGroup.windows.firstIndex(of: window) else { return }

        let tabsToClose = tabGroup.windows.enumerated().filter { $0.offset > currentIndex }
        guard !tabsToClose.isEmpty else { return }

        undoManager?.beginUndoGrouping()
        defer {
            undoManager?.endUndoGrouping()
        }

        for (_, candidate) in tabsToClose {
            if let controller = candidate.windowController as? TerminalController {
                controller.closeTabImmediately(registerRedo: false)
            }
        }

        if let undoManager {
            undoManager.setActionName("Close Tabs to the Right")

            undoManager.registerUndo(
                withTarget: self,
                expiresAfter: undoExpiration
            ) { target in
                DispatchQueue.main.async {
                    target.window?.makeKeyAndOrderFront(nil)
                }

                undoManager.registerUndo(
                    withTarget: target,
                    expiresAfter: target.undoExpiration
                ) { target in
                    target.closeTabsOnTheRightImmediately()
                }
            }
        }
    }

    /// Closes the current window (including any other tabs) immediately and without
    /// confirmation. This will setup proper undo state so the action can be undone.
    func closeWindowImmediately() {
        guard let window = window else { return }

        cancelPendingInitialPresentation()

        registerUndoForCloseWindow()

        let closingControllers: [TerminalController]
        if let tabGroup = window.tabGroup, tabGroup.windows.count > 1 {
            closingControllers = tabGroup.windows.compactMap { $0.windowController as? TerminalController }
        } else {
            closingControllers = [self]
        }

        let saveState = ghostty.config.sessionRestore ? ghostty.config.windowSaveState : "never"
        SessionPersistence.performWindowClose(
            closing: closingControllers,
            windowSaveState: saveState
        ) {
            if let tabGroup = window.tabGroup, tabGroup.windows.count > 1 {
                tabGroup.windows.forEach { window in
                    // Clear out the surfacetree to ensure there is no undo state.
                    // This prevents unnecessary undos registered since AppKit may
                    // process them on later ticks so we can't just disable undo registration.
                    if let controller = window.windowController as? TerminalController {
                        controller.cancelPendingInitialPresentation()
                        controller.surfaceTree = .init()
                    }

                    window.close()
                }
            } else {
                window.close()
            }
        }
    }

    /// Registers undo for closing window(s), handling both single windows and tab groups.
    private func registerUndoForCloseWindow() {
        guard let undoManager, undoManager.isUndoRegistrationEnabled else { return }
        guard let window else { return }

        // If we don't have a tab group or we don't have multiple tabs, then
        // do a normal single window close.
        guard let tabGroup = window.tabGroup,
              tabGroup.windows.count > 1 else {
            // No tabs, just save this window's state
            if let closeState {
                // Register undo action to restore the window
                undoManager.setActionName("Close Window")
                undoManager.registerUndo(
                    withTarget: ghostty,
                    expiresAfter: undoExpiration) { ghostty in
                        let newController = TerminalController.restore(
                            ghostty,
                            from: closeState,
                            activate: true)

                        // Register redo action
                        undoManager.registerUndo(
                            withTarget: newController,
                            expiresAfter: newController.undoExpiration) { target in
                                target.closeWindowImmediately()
                            }
                    }
            }

            return
        }

        // Multiple windows in tab group - collect both live and deferred tabs
        // in native tab order. The closing group itself must not be retained.
        let closeStates = tabGroup.windows.compactMap { tabWindow -> CloseState? in
            guard let controller = tabWindow.windowController as? TerminalController,
                  let closeState = controller.closeState else { return nil }
            return closeState.withoutTabGroup()
        }
        let keyWindowIndex = tabGroup.windows.firstIndex { $0.isKeyWindow }

        // Register undo action to restore all windows
        guard !closeStates.isEmpty else { return }

        undoManager.setActionName("Close Window")
        undoManager.registerUndo(
            withTarget: ghostty,
            expiresAfter: undoExpiration
        ) { ghostty in
            // Restore all windows in the tab group. Deferred tabs stay lazy
            // until the restored selected tab becomes key.
            let controllers = closeStates.map { closeState in
                TerminalController.restore(
                    ghostty,
                    from: closeState,
                    activate: false)
            }

            // The first controller becomes the parent window for all tabs.
            // If we don't have a first controller (shouldn't be possible?)
            // then we can't restore tabs.
            guard let firstController = controllers.first else { return }

            // Add all subsequent controllers as tabs in their exact original order.
            // Do not show deferred controllers here; the selected one becomes
            // key below and activates through `windowDidBecomeKey`.
            let trailingControllers = Array(controllers.dropFirst())
            var standaloneControllers: [TerminalController] = []
            if let firstWindow = firstController.window {
                let trailingWindows = trailingControllers.compactMap(\.window)
                let attachResult = firstWindow.appendTabbedWindowsInOrder(trailingWindows)
                let attachedSet = Set(attachResult.attached.map(ObjectIdentifier.init))
                for controller in trailingControllers {
                    guard let newWindow = controller.window,
                          attachedSet.contains(ObjectIdentifier(newWindow)) else {
                        standaloneControllers.append(controller)
                        continue
                    }
                }
            } else {
                standaloneControllers = trailingControllers
            }

            let requestedController: TerminalController
            if let keyWindowIndex, keyWindowIndex < controllers.count {
                requestedController = controllers[keyWindowIndex]
            } else {
                requestedController = controllers.last ?? firstController
            }
            let groupedSelection = standaloneControllers.contains { $0 === requestedController }
                ? firstController
                : requestedController
            groupedSelection.window?.makeKeyAndOrderFront(nil)

            // Failed attachments become visible standalone windows. Deferred
            // controllers must materialize before showing because no native tab
            // selection event will activate them.
            for controller in standaloneControllers {
                controller.activatePendingRestorationIfNeeded()
                controller.showWindow(nil)
            }
            requestedController.window?.makeKeyAndOrderFront(nil)

            // Register redo action on the first controller
            undoManager.registerUndo(
                withTarget: firstController,
                expiresAfter: firstController.undoExpiration
            ) { target in
                target.closeWindowImmediately()
            }
        }
    }

    /// Close all windows, asking for confirmation if necessary.
    static func closeAllWindows() {
        // The window we use for confirmations. Try to find the first window that
        // needs quit confirmation. This lets us attach the confirmation to something
        // that is running.
        guard let confirmWindow = all
            .first(where: { $0.surfaceTree.contains(where: { $0.needsConfirmQuit }) })?
            .surfaceTree.first(where: { $0.needsConfirmQuit })?
            .window
        else {
            closeAllWindowsImmediately()
            return
        }

        let alert = NSAlert()
        alert.messageText = String(localized: "Close All Windows?")
        alert.informativeText = String(localized: "All terminal sessions will be terminated.")
        alert.addButton(withTitle: String(localized: "Close All Windows"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.alertStyle = .warning
        alert.beginSheetModal(for: confirmWindow, completionHandler: { response in
            if response == .alertFirstButtonReturn {
                // This is important so that we avoid losing focus when Stage
                // Manager is used (#8336)
                alert.window.orderOut(nil)
                closeAllWindowsImmediately()
            }
        })
    }

    static private func closeAllWindowsImmediately() {
        let controllers = all
        let saveState: String
        if let appDelegate = NSApp.delegate as? AppDelegate,
           appDelegate.ghostty.config.sessionRestore {
            saveState = appDelegate.ghostty.config.windowSaveState
        } else {
            saveState = "never"
        }

        let undoManager = (NSApp.delegate as? AppDelegate)?.undoManager
        undoManager?.beginUndoGrouping()
        SessionPersistence.performWindowClose(
            closing: controllers,
            windowSaveState: saveState
        ) {
            controllers.forEach { $0.closeWindowImmediately() }
        }
        undoManager?.setActionName("Close All Windows")
        undoManager?.endUndoGrouping()
    }

    // MARK: Undo/Redo

    /// The state that we require to recreate a TerminalController from an undo.
    struct UndoState {
        let frame: NSRect
        let surfaceTree: SplitTree<Ghostty.SurfaceView>
        let focusedSurface: UUID?
        let tabIndex: Int?
        weak var tabGroup: NSWindowTabGroup?
        let tabColor: TerminalTabColor
        let rightSidebarSelectedModule: SidebarModule
    }

    private struct DeferredUndoState {
        let frame: NSRect
        let persistedState: SessionPersistence.PersistedTabState
        let cachedTitle: String
        let tabIndex: Int?
        weak var tabGroup: NSWindowTabGroup?
    }

    private enum CloseState {
        case live(UndoState)
        case deferred(DeferredUndoState)

        func withoutTabGroup() -> CloseState {
            switch self {
            case .live(var state):
                state.tabGroup = nil
                return .live(state)
            case .deferred(var state):
                state.tabGroup = nil
                return .deferred(state)
            }
        }
    }

    private static func restore(
        _ ghostty: Ghostty.App,
        from closeState: CloseState,
        activate: Bool
    ) -> TerminalController {
        switch closeState {
        case .live(let undoState):
            return TerminalController(ghostty, with: undoState)

        case .deferred(let state):
            let controller = TerminalController(ghostty, withSurfaceTree: .init())
            controller.configurePendingRestoration(
                state.persistedState,
                cachedTitle: state.cachedTitle)
            controller.enablePendingRestorationActivation()

            if let window = controller.window {
                window.setFrame(state.frame, display: true)
                if let tabGroup = state.tabGroup, let tabIndex = state.tabIndex {
                    if tabIndex < tabGroup.windows.count {
                        tabGroup.windows[tabIndex].addTabbedWindowSafely(window, ordered: .below)
                    } else {
                        tabGroup.windows.last?.addTabbedWindowSafely(window, ordered: .above)
                    }
                }
            }

            if activate {
                controller.activatePendingRestorationIfNeeded()
                controller.showWindow(nil)
                controller.window?.makeKeyAndOrderFront(nil)
            }
            return controller
        }
    }

    convenience init(_ ghostty: Ghostty.App, with undoState: UndoState) {
        self.init(ghostty, withSurfaceTree: undoState.surfaceTree)
        rightSidebarSelectedModule = undoState.rightSidebarSelectedModule

        // Show the window and restore its frame
        showWindow(nil)
        if let window {
            window.setFrame(undoState.frame, display: true)
            if let terminalWindow = window as? TerminalWindow {
                terminalWindow.tabColor = undoState.tabColor
            }

            // If we have a tab group and index, restore the tab to its original position
            if let tabGroup = undoState.tabGroup,
               let tabIndex = undoState.tabIndex {
                if tabIndex < tabGroup.windows.count {
                    // Find the window that is currently at that index
                    let currentWindow = tabGroup.windows[tabIndex]
                    currentWindow.addTabbedWindowSafely(window, ordered: .below)
                } else {
                    tabGroup.windows.last?.addTabbedWindowSafely(window, ordered: .above)
                }

                // Make it the key window
                window.makeKeyAndOrderFront(nil)
            }

            // Restore focus to the previously focused surface
            if let focusedUUID = undoState.focusedSurface,
               let focusTarget = surfaceTree.first(where: { $0.id == focusedUUID }) {
                DispatchQueue.main.async {
                    Ghostty.moveFocus(to: focusTarget, from: nil)
                }
            } else if let focusedSurface = surfaceTree.first {
                // No prior focused surface or we can't find it, let's focus
                // the first.
                self.focusedSurface = focusedSurface
                DispatchQueue.main.async {
                    Ghostty.moveFocus(to: focusedSurface, from: nil)
                }
            }
        }
    }

    private var closeState: CloseState? {
        if let undoState {
            return .live(undoState)
        }
        guard let window, pendingRestorationState != nil else { return nil }
        return .deferred(.init(
            frame: window.frame,
            persistedState: persistedTabState,
            cachedTitle: window.title,
            tabIndex: window.tabGroup?.windows.firstIndex(of: window),
            tabGroup: window.tabGroup))
    }

    /// The current undo state for this controller
    var undoState: UndoState? {
        guard let window else { return nil }
        guard !surfaceTree.isEmpty else { return nil }
        return .init(
            frame: window.frame,
            surfaceTree: surfaceTree,
            focusedSurface: focusedSurface?.id,
            tabIndex: window.tabGroup?.windows.firstIndex(of: window),
            tabGroup: window.tabGroup,
            tabColor: (window as? TerminalWindow)?.tabColor ?? .none,
            rightSidebarSelectedModule: rightSidebarSelectedModule)
    }

    // MARK: - NSWindowController

    override func windowWillLoad() {
        // We do NOT want to cascade because we handle this manually from the manager.
        shouldCascadeWindows = false
    }

    override func windowDidLoad() {
        super.windowDidLoad()
        guard let window else { return }

        // I copy this because we may change the source in the future but also because
        // I regularly audit our codebase for "ghostty.config" access because generally
        // you shouldn't use it. Its safe in this case because for a new window we should
        // use whatever the latest app-level config is.
        let config = ghostty.config

        // Adeck manages session restoration itself through SessionPersistence.
        // Native restoration would duplicate restored windows and may be disabled
        // independently by MDM, so every terminal window opts out explicitly.
        window.isRestorable = false

        // Keep sidebar toggles in the titlebar; the rails themselves remain
        // below it in the window's safe content area.
        if usesVerticalTabs {
            (window as? TerminalWindow)?.enableVerticalSidebarTitlebarControls()
        }

        // If we have only a single surface (no splits) and there is a default size then
        // we should resize to that default size.
        if case let .leaf(view) = surfaceTree.root {
            // If this is our first surface then our focused surface will be nil
            // so we force the focused surface to the leaf.
            focusedSurface = view
        }

        // Create the vertical tab rail model now that the window exists. It's
        // always created (cheap) but only rendered when macos-window-tabs = left.
        let tabsModel = WindowTabsModel(window: window)
        self.tabsModel = tabsModel

        // Initialize our content view with the pure AppKit workspace host so shared
        // left/right chrome views can be reparented across tabs in O(1).
        let hostView = TerminalWorkspaceHostView(controller: self, ghostty: ghostty)
        self.workspaceHostView = hostView
        let container = TerminalViewContainer(contentView: hostView)

        // Set the initial content size on the container so that
        // intrinsicContentSize returns the correct value immediately,
        // without waiting for @FocusedValue to propagate through the
        // SwiftUI focus chain.
        container.initialContentSize = focusedSurface?.initialSize

        window.contentView = container

        // If we have a default size, we want to apply it.
        if let defaultSize {
            defaultSize.apply(to: window)

            if case .contentIntrinsicSize = defaultSize {
                if let screen = window.screen ?? NSScreen.main {
                    let frame = self.adjustForWindowPosition(frame: window.frame, on: screen)
                    window.setFrameOrigin(frame.origin)
                }
            }
        }

        // In various situations, macOS automatically tabs new windows. Ghostty handles
        // its own tabbing so we DONT want this behavior. This detects this scenario and undoes
        // it.
        //
        // Example scenarios where this happens:
        //   - When the system user tabbing preference is "always"
        //   - When the "+" button in the tab bar is clicked
        //
        // We don't run this logic in fullscreen because in fullscreen this will end up
        // removing the window and putting it into its own dedicated fullscreen, which is not
        // the expected or desired behavior of anyone I've found.
        //
        // We also only run this when the system tabbing preference is "always",
        // which is the only scenario AppKit will have auto-tabbed a fresh window
        // at this point: the tab bar "+" button goes through newWindowForTab
        // which we route through our own tab logic. This check matters because
        // accessing `window.tabGroup` materializes the window's tab group
        // machinery, which takes ~15-20ms and is otherwise not needed during
        // window creation.
        if NSWindow.userTabbingPreference == .always,
           !window.styleMask.contains(.fullScreen) {
            // If we have more than 1 window in our tab group we know we're a new window.
            // Since Ghostty manages tabbing manually this will never be more than one
            // at this point in the AppKit lifecycle (we add to the group after this).
            if let tabGroup = window.tabGroup, tabGroup.windows.count > 1 {
                window.tabGroup?.removeWindow(window)
            }
        }

        // Apply any additional appearance-related properties to the new window. We
        // apply this based on the root config and immediately bind the initial
        // single-leaf surface so title and appearance publishers are wired before
        // the window is ordered front.
        syncAppearance(.init(config))
        if let focusedSurface {
            focusedSurfaceDidChange(to: focusedSurface)
        }

        // If the vertical tab rail is enabled, hide the native top tab bar.
        applyVerticalTabsStyleIfNeeded()
    }

    /// Synchronizes a newly attached tab window's native tab-bar suppression,
    /// shortcut labels, vertical rail model, titlebar controls/title, and
    /// SwiftUI/AppKit layout before it swaps onto screen.
    private func prepareNewTabForPresentation(selectedWindow: NSWindow) {
        applyVerticalTabsStyleIfNeeded()
        relabelTabs()
        tabsModel?.prepareForPresentation(selectedWindow: selectedWindow)
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: self, in: selectedWindow)
        if let terminalWindow = selectedWindow as? TerminalWindow {
            terminalWindow.syncWindowTitleAppearance()
        }
        selectedWindow.layoutIfNeeded()
    }

    /// Tabs already attached to a multi-window native tab group inherit their
    /// group's frame and must not re-apply standalone window placement or
    /// `LastWindowPosition` restoration inside `showWindow(_:)`.
    nonisolated static func shouldApplyInitialWindowPlacement(
        isAttachedToTabGroup: Bool
    ) -> Bool {
        !isAttachedToTabGroup
    }

    /// Setup correct window frame before showing the window
    override func showWindow(_ sender: Any?) {
        guard let terminalWindow = window as? TerminalWindow else { return }

        (NSApp.delegate as? AppDelegate)?.promoteFromBackgroundLoginModeIfNeeded(activate: true)

        let isAttachedToTabGroup = (terminalWindow.tabGroup?.windows.count ?? 0) > 1
        if Self.shouldApplyInitialWindowPlacement(isAttachedToTabGroup: isAttachedToTabGroup) {
            // Set the initial window position. This must happen after the window
            // is fully set up (content view, toolbar, default size) so that
            // decorations added by subclass awakeFromNib (e.g. toolbar for tabs
            // style) don't change the frame after the position is restored.
            let originChanged = terminalWindow.setInitialWindowPosition(
                x: derivedConfig.windowPositionX,
                y: derivedConfig.windowPositionY,
            )
            let restored = LastWindowPosition.shared.restore(
                terminalWindow,
                origin: !originChanged,
                size: defaultSize == nil,
            )

            // If nothing is changed for the frame,
            // we should center the window
            if !originChanged, !restored {
                // This doesn't work in `windowDidLoad` somehow
                terminalWindow.center()
            }
        }

        TabGroupChromeCoordinatorRegistry.shared.activate(controller: self, in: terminalWindow)
        super.showWindow(sender)

        syncAppearance()
    }

    // Shows the "+" button in the tab bar, responds to that click.
    override func newWindowForTab(_ sender: Any?) {
        if let surface = self.focusedSurface?.surface {
            ghostty.newTab(surface: surface)
        }
    }

    // MARK: NSWindowDelegate

    // TabGroupCloseCoordinator.Controller
    lazy private(set) var tabGroupCloseCoordinator = TabGroupCloseCoordinator()

    override func windowShouldClose(_ sender: NSWindow) -> Bool {
        tabGroupCloseCoordinator.windowShouldClose(sender) { [weak self] scope in
            guard let self else { return }
            switch scope {
            case .tab: closeTab(nil)
            case .window:
                guard self.window?.isFirstWindowInTabGroup ?? false else { return }
                closeWindow(nil)
            }
        }

        // We will always explicitly close the window using the above
        return false
    }

    override func windowWillClose(_ notification: Notification) {
        visualAgentLaunchScheduler?.cancel()
        visualAgentLaunchScheduler = nil
        pendingVisualAgentLaunch = nil
        visualAgentPresentation = nil
        toolDeck.teardownAll()
        EmbeddedToolTabManager.shared.unregister(self)
        cancelPendingRestoration()
        pendingRestorationState = nil
        pendingRestorationAllowsAutoResumeAgents = false
        isHibernated = false
        AgentHibernationController.shared.refreshHibernatedCount()
        if let window {
            Self.pendingRestorationControllers.release(for: window)
            TabHoverDetailController.shared.endHover(for: ObjectIdentifier(window))
        }
        workspaceHostView?.teardown()
        workspaceHostView = nil
        super.windowWillClose(notification)
        cancelPendingInitialPresentation()
        surfaceAppearanceCancellables.removeAll()
        tabBarVisibleObservation?.invalidate()
        tabBarVisibleObservation = nil
        tabsModel?.prepareForWindowClose()
        tabsModel = nil
        if let window {
            TabGroupChromeCoordinatorRegistry.shared.unregister(window: window)
        }
        self.relabelTabs()

        // Teardown has already marked this controller closing and removed its content.
        // Persist before returning: another main-loop turn is not guaranteed when the
        // final tab closes or the process exits. The writer drains earlier autosaves.
        let saveState = ghostty.config.sessionRestore ? ghostty.config.windowSaveState : "never"
        SessionPersistence.terminalDidClose(windowSaveState: saveState)

        // If we remove a window, we reset the cascade point to the key window so that
        // the next window cascade's from that one.
        if let focusedWindow = NSApplication.shared.keyWindow {
            // If we are NOT the focused window, then we are a tabbed window. If we
            // are closing a tabbed window, we want to set the cascade point to be
            // the next cascade point from this window.
            if focusedWindow != window {
                // The cascadeTopLeft call below should NOT move the window. Starting with
                // macOS 15, we found that specifically when used with the new window snapping
                // features of macOS 15, this WOULD move the frame. So we keep track of the
                // old frame and restore it if necessary. Issue:
                // https://github.com/ghostty-org/ghostty/issues/2565
                let oldFrame = focusedWindow.frame

                Self.lastCascadePoint = focusedWindow.cascadeTopLeft(from: .zero)

                if focusedWindow.frame != oldFrame {
                    focusedWindow.setFrame(oldFrame, display: true)
                }

                return
            }

            // If we are the focused window, then we set the last cascade point to
            // our own frame so that it shows up in the same spot.
            let frame = focusedWindow.frame
            Self.lastCascadePoint = NSPoint(x: frame.minX, y: frame.maxY)
        }
    }

    override func windowDidBecomeKey(_ notification: Notification) {
        toolDeck.resumeVisibleToolTabs()
        EmbeddedToolTabManager.shared.suspendInactiveTabs(
            keepMostRecent: EmbeddedToolTabManager.maxWarmInactiveTabs
        )
        AgentHibernationController.shared.recordInteraction(for: self)
        activatePendingRestorationIfNeeded()
        // Reparent shared chrome and reconcile overlay visibility BEFORE
        // `super.windowDidBecomeKey` runs focus restoration, so native tab bar
        // and Window-menu tab switches detect the sibling switch and restore
        // focus against the final chrome/overlay state.
        if NSApp.isActive {
            acknowledgeVisibleTabAlertsForViewing()
        }
        tabsModel?.prepareForPresentation(selectedWindow: window)
        if let window {
            TabGroupChromeCoordinatorRegistry.shared.activate(controller: self, in: window)
        }
        super.windowDidBecomeKey(notification)
        restorePendingFirstResponderIfNeeded()
        self.relabelTabs()
        self.fixTabBar()
        if let window {
            TabSwitchProfiler.shared.finishIfMatching(windowID: ObjectIdentifier(window))
        }
    }

    override func windowDidMove(_ notification: Notification) {
        super.windowDidMove(notification)
        self.fixTabBar()

        // Whenever we move save our last position for the next start.
        LastWindowPosition.shared.save(window)
    }

    override func windowDidResize(_ notification: Notification) {
        super.windowDidResize(notification)

        // Whenever we resize save our last position and size for the next start.
        LastWindowPosition.shared.save(window)

        if let window = self.window as? TerminalWindow {
            // Expand the title frame to new width.
            // This is needed because when the new window size becomes bigger,
            // window's title will be clipped again.
            window.syncWindowTitleAppearance()
        }
    }

    override func windowDidBecomeMain(_ notification: Notification) {
        activatePendingRestorationIfNeeded()
        super.windowDidBecomeMain(notification)
        if let window,
           window.tabGroup?.selectedWindow == nil || window.tabGroup?.selectedWindow === window {
            TabGroupChromeCoordinatorRegistry.shared.activate(controller: self, in: window)
        }

        // Whenever we get focused, use that as our last window position for
        // restart. This differs from Terminal.app but matches iTerm2 behavior
        // and I think its sensible.
        LastWindowPosition.shared.save(window)

        // Remember our last main
        Self.lastMain = self
    }

    // Called when the window will be encoded. We handle the data encoding here in the
    // window controller.
    func window(_ window: NSWindow, willEncodeRestorableState state: NSCoder) {
        let data = TerminalRestorableState(from: self)
        data.encode(with: state)
    }

    // MARK: First Responder

    @IBAction func newWindow(_ sender: Any?) {
        if let surface = focusedSurface?.surface {
            ghostty.newWindow(surface: surface)
        }
    }

    @IBAction func newTab(_ sender: Any?) {
        AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: window)
        if let surface = focusedSurface?.surface {
            ghostty.newTab(surface: surface)
        }
    }

    @IBAction func newVisualAgentSession(_ sender: Any?) {
        FloatingBubbleCoordinator.shared.noteFeatureUsed(FloatingBubbleID.visualAgent)
        _ = VisualAgentSessionLauncher.openCreationCanvas(
            ghostty: ghostty,
            anchorWindow: window
        )
    }

    @IBAction func toggleVisualAgentView(_ sender: Any?) {
        FloatingBubbleCoordinator.shared.noteFeatureUsed(FloatingBubbleID.visualAgent)
        _ = toggleVisualAgentAndTerminal()
    }

    @IBAction override func close(_ sender: Any) {
        if AdeckDaemonRailWorkspaceStore.shared.isPresentingAdeckDaemon(for: window) {
            AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: window)
            return
        }
        if toolDeck.isFocusedGroupShowingToolTab {
            toolDeck.closeActiveToolTab()
            return
        }
        if visualAgentPresentation != nil {
            closeTab(sender)
            return
        }
        super.close(sender)
    }

    @IBAction override func splitMoveFocusPrevious(_ sender: Any) {
        if EmbeddedToolTabsSettings.isEnabled(),
           EmbeddedToolTabManager.shared.navigateSplitsAndTabs(from: self, direction: .previous) {
            return
        }
        super.splitMoveFocusPrevious(sender)
    }

    @IBAction override func splitMoveFocusNext(_ sender: Any) {
        if EmbeddedToolTabsSettings.isEnabled(),
           EmbeddedToolTabManager.shared.navigateSplitsAndTabs(from: self, direction: .next) {
            return
        }
        super.splitMoveFocusNext(sender)
    }

    @objc func copyAgentSessionID(_ sender: Any?) {
        AgentSessionActions.copySessionID(from: self)
    }

    @objc func copyAgentResumeCommand(_ sender: Any?) {
        AgentSessionActions.copyResumeCommand(from: self)
    }

    @objc func forkAgentSession(_ sender: Any?) {
        AgentSessionActions.forkSession(from: self, target: .newTerminal)
    }

    @objc func forkAgentSessionVisually(_ sender: Any?) {
        AgentSessionActions.forkSession(from: self, target: .visual)
    }

    @objc func resumeLastAgentSession(_ sender: Any?) {
        guard let item = sender as? NSMenuItem,
              let surface = item.representedObject as? Ghostty.SurfaceView else { return }
        AgentSessionActions.resumeLastSession(in: surface, target: .currentTerminal)
    }

    @objc func resumeLastAgentSessionInNewTerminal(_ sender: Any?) {
        guard let item = sender as? NSMenuItem,
              let surface = item.representedObject as? Ghostty.SurfaceView else { return }
        AgentSessionActions.resumeLastSession(in: surface, target: .newTerminal)
    }

    @objc func resumeLastAgentSessionVisually(_ sender: Any?) {
        guard let item = sender as? NSMenuItem,
              let surface = item.representedObject as? Ghostty.SurfaceView else { return }
        AgentSessionActions.resumeLastSession(in: surface, target: .visual)
    }

    @IBAction func closeTab(_ sender: Any?) {
        guard let window = window else { return }
        guard toolDeck.confirmCloseAllDirtyToolTabs() else { return }
        // An unbound visual creation canvas has only an idle shell; close it immediately.
        if visualAgentPresentation?.isCreating == true {
            closeTabImmediately()
            return
        }
        if case .streamingSession(let binding) = visualAgentPresentation {
            let stopStream = {
                Task.detached(priority: .userInitiated) {
                    _ = try? await AdeckDaemonClient.shared.stopDirectAgentTurn(sessionID: binding.sessionID)
                }
            }
            if binding.isRunning {
                confirmClose(
                    messageText: String(localized: "Close Tab?"),
                    informativeText: String(localized: "This streaming Agent session is still running. Closing the tab will stop it.")
                ) {
                    stopStream()
                    self.closeTabImmediately()
                }
                return
            }
            stopStream()
            closeTabImmediately()
            return
        }
        guard window.tabGroup?.windows.count ?? 0 > 1 else {
            closeWindow(sender)
            return
        }

        guard surfaceTree.contains(where: { $0.needsConfirmQuit }) else {
            closeTabImmediately()
            return
        }

        confirmClose(
            messageText: String(localized: "Close Tab?"),
            informativeText: String(localized: "The terminal still has a running process. If you close the tab the process will be killed.")
        ) {
            self.closeTabImmediately()
        }
    }

    @IBAction func closeOtherTabs(_ sender: Any?) {
        guard let window = window else { return }
        guard let tabGroup = window.tabGroup else { return }

        // If we only have one window then we have no other tabs to close
        guard tabGroup.windows.count > 1 else { return }

        // Prompt for unsaved edits in other tabs' embedded tool decks first.
        for candidate in tabGroup.windows where candidate != self.window {
            if let controller = candidate.windowController as? TerminalController,
               controller.embeddedToolDeck.hasUnsavedChanges {
                guard controller.embeddedToolDeck.confirmCloseAllDirtyToolTabs() else { return }
            }
        }

        // Check if we have to confirm close.
        guard tabGroup.windows.contains(where: { window in
            // Ignore ourself
            if window == self.window { return false }

            // Ignore non-terminals
            guard let controller = window.windowController as? TerminalController else {
                return false
            }

            // Check if any surfaces require confirmation
            return controller.surfaceTree.contains(where: { $0.needsConfirmQuit })
        }) else {
            self.closeOtherTabsImmediately()
            return
        }

        confirmClose(
            messageText: String(localized: "Close Other Tabs?"),
            informativeText: String(localized: "At least one other tab still has a running process. If you close the tab the process will be killed.")
        ) {
            self.closeOtherTabsImmediately()
        }
    }

    @IBAction func closeTabsOnTheRight(_ sender: Any?) {
        guard let window = window else { return }
        guard let tabGroup = window.tabGroup else { return }
        guard let currentIndex = tabGroup.windows.firstIndex(of: window) else { return }

        let tabsToClose = tabGroup.windows.enumerated().filter { $0.offset > currentIndex }
        guard !tabsToClose.isEmpty else { return }

        // Prompt for unsaved edits in embedded tool decks to the right first.
        for (_, candidate) in tabsToClose {
            if let controller = candidate.windowController as? TerminalController,
               controller.embeddedToolDeck.hasUnsavedChanges {
                guard controller.embeddedToolDeck.confirmCloseAllDirtyToolTabs() else { return }
            }
        }

        let needsConfirm = tabsToClose.contains { (_, candidate) in
            guard let controller = candidate.windowController as? TerminalController else {
                return false
            }

            return controller.surfaceTree.contains(where: { $0.needsConfirmQuit })
        }

        if !needsConfirm {
            self.closeTabsOnTheRightImmediately()
            return
        }

        confirmClose(
            messageText: String(localized: "Close Tabs on the Right?"),
            informativeText: String(localized: "At least one tab to the right still has a running process. If you close the tab the process will be killed.")
        ) {
            self.closeTabsOnTheRightImmediately()
        }
    }

    @IBAction func returnToDefaultSize(_ sender: Any?) {
        guard let window, let defaultSize else { return }
        defaultSize.apply(to: window)
    }

    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame: NSRect) -> NSRect {
        window.managedSizingScreen?.visibleFrame ?? defaultFrame
    }

    /// Resize the window so that the given surface is the given size, keeping
    /// any zero dimension as is. This is only done if the surface is the only
    /// terminal in the window, since otherwise it would resize other terminals
    /// (including other tabs, which share the window frame).
    func resizeWindow(_ surfaceView: Ghostty.SurfaceView, to size: NSSize) -> Bool {
        guard let window,
              let screen = window.managedSizingScreen,
              case .leaf(let view) = surfaceTree.root, view == surfaceView,
              !surfaceView.inspectorVisible,
              (window.tabGroup?.windows.count ?? 1) == 1,
              !(fullscreenStyle?.isFullscreen ?? false),
              !window.isZoomed,
              !TerminalWindowGeometry.isMaximized(window.frame, on: screen.visibleFrame)
        else { return false }

        // Resize the window by the change in surface size so the titlebar and
        // any other views are accounted for.
        let dw = size.width > 0 ? size.width - surfaceView.frame.width : 0
        let dh = size.height > 0 ? size.height - surfaceView.frame.height : 0

        // Clamp to the screen first so the terminal is only resized once, and
        // keep the top-left corner in place (the origin is the bottom-left).
        let visible = screen.visibleFrame
        var frame = window.frame
        frame.size.width = min(frame.width + dw, visible.width)
        frame.size.height = min(frame.height + dh, visible.height)
        frame.origin.y = window.frame.maxY - frame.height
        frame = TerminalWindowGeometry.constrained(frame, to: visible)
        window.setFrame(frame, display: true)
        return true
    }

    @IBAction override func closeWindow(_ sender: Any?) {
        guard let window = window else { return }

        // We need to check all the windows in our tab group for confirmation
        // if we're closing the window. If we don't have a tabgroup for any
        // reason we check ourselves.
        let windows: [NSWindow] = window.tabGroup?.windows ?? [window]
        // Check if any embedded tool decks in the group have unsaved edits.
        let controllersWithDirtyTools = windows
            .compactMap({ $0.windowController as? TerminalController })
            .filter({ $0.embeddedToolDeck.hasUnsavedChanges })
        for controller in controllersWithDirtyTools {
            guard controller.embeddedToolDeck.confirmCloseAllDirtyToolTabs() else { return }
        }

        let confirmControllers = windows
            .compactMap({ $0.windowController as? TerminalController })
            .filter({ $0.surfaceTree.contains(where: { $0.needsConfirmQuit }) })
        guard
            !confirmControllers.isEmpty
        else {
            closeWindowImmediately()
            return
        }
        if confirmControllers.count == 1 {
            // We call confirmClose on the proper controller so the alert is
            // attached to the window that needs confirmation.
            confirmControllers[0].confirmClose(
                messageText: "Close Window?",
                informativeText: "All terminal sessions in this window will be terminated.",
            ) {
                self.closeWindowImmediately()
            }
            return
        }

        Task {
            let alert = NSAlert.reviewWindowsAlert(
                messageText: String(localized: "You have \(confirmControllers.count) windows with running processes. Do you want to review these windows before closing?"),
                terminateNowButtonTitle: String(localized: "Close")
            )
            switch await alert.beginSheetModal(for: window) {
            case .alertFirstButtonReturn:
                await reviewWindows(confirmControllers, window: window)
            case .alertSecondButtonReturn:
                closeWindowImmediately()
            default:
                break
            }
        }
    }

    private func reviewWindows(_ controllers: [TerminalController], window: NSWindow) async {
        for controller in controllers {
            let response = await controller.confirmCloseAsync(
                messageText: String(localized: "Close Window?"),
                informativeText: String(localized: "All terminal sessions in this window will be terminated."),
            )

            if [.OK, .alertFirstButtonReturn].contains(response) {
                controller.closeTabImmediately()
                continue
            } else {
                return
            }
        }
    }

    @IBAction func toggleGhosttyFullScreen(_ sender: Any?) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.toggleFullscreen(surface: surface)
    }

    @IBAction func toggleTerminalInspector(_ sender: Any?) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.toggleTerminalInspector(surface: surface)
    }

    // MARK: - TerminalViewDelegate

    override func focusedSurfaceDidChange(to: Ghostty.SurfaceView?) {
        super.focusedSurfaceDidChange(to: to)
        workspaceHostView?.syncFocusedSurface(to)

        // The left vertical tab rail renders split titles inline and gives the
        // focused split extra layout priority. Split focus changes don't mutate
        // `surfaceTree`, so explicitly refresh the rail when focus moves.
        if usesVerticalTabs {
            NotificationCenter.default.post(name: .ghosttyTabsDidChange, object: nil)
        }

        // We always cancel our event listener
        surfaceAppearanceCancellables.removeAll()

        // When our focus changes, we update our window appearance based on the
        // currently focused surface.
        guard let focusedSurface else { return }
        syncAppearance(focusedSurface.derivedConfig)

        // We also want to get notified of certain changes to update our appearance.
        focusedSurface.$derivedConfig
            .dropFirst()
            .sink { [weak self, weak focusedSurface] _ in self?.syncAppearanceOnPropertyChange(focusedSurface) }
            .store(in: &surfaceAppearanceCancellables)
        focusedSurface.$backgroundColor
            .dropFirst()
            .sink { [weak self, weak focusedSurface] _ in self?.syncAppearanceOnPropertyChange(focusedSurface) }
            .store(in: &surfaceAppearanceCancellables)
    }

    private func syncAppearanceOnPropertyChange(_ surface: Ghostty.SurfaceView?) {
        guard let surface else { return }
        DispatchQueue.main.async { [weak self, weak surface] in
            guard let surface else { return }
            guard let self else { return }
            guard self.focusedSurface == surface else { return }
            self.syncAppearance(surface.derivedConfig)
        }
    }

    // MARK: - Notifications

    @objc private func onMoveTab(notification: SwiftUI.Notification) {
        guard let target = notification.object as? Ghostty.SurfaceView else { return }
        guard target == self.focusedSurface else { return }
        guard let window = self.window else { return }

        // Get the move action
        guard let action = notification.userInfo?[Notification.Name.GhosttyMoveTabKey] as? Ghostty.Action.MoveTab else { return }
        guard action.amount != 0 else { return }

        // Determine our current selected index
        guard let windowController = window.windowController else { return }
        guard let tabGroup = windowController.window?.tabGroup else { return }
        guard let selectedWindow = tabGroup.selectedWindow else { return }
        let tabbedWindows = tabGroup.windows
        guard tabbedWindows.count > 0 else { return }
        guard let selectedIndex = tabbedWindows.firstIndex(where: { $0 == selectedWindow }) else { return }

        // Determine the final index we want to insert our tab
        let finalIndex: Int
        if action.amount < 0 {
            finalIndex = selectedIndex - min(selectedIndex, -action.amount)
        } else {
            let remaining: Int = tabbedWindows.count - 1 - selectedIndex
            finalIndex = selectedIndex + min(remaining, action.amount)
        }

        // If our index is the same we do nothing
        guard finalIndex != selectedIndex else { return }

        // Get our target window
        let targetWindow = tabbedWindows[finalIndex]

        // Moving tabs on macOS 26 RC causes very nasty visual glitches in the titlebar tabs.
        // I believe this is due to messed up constraints for our hacky tab bar. I'd like to
        // find a better workaround. For now, this improves things dramatically.
        //
        // Reproduction: titlebar tabs, create two tabs, "move tab left"
        if #available(macOS 26, *) {
            if window is TitlebarTabsTahoeTerminalWindow {
                // Move the tabs we pass over to the other side of our tab
                // instead of moving our tab: removing the selected tab makes
                // AppKit briefly show a neighbor.
                if action.amount < 0 {
                    for passed in tabbedWindows[finalIndex..<selectedIndex].reversed() {
                        tabGroup.removeWindow(passed)
                        selectedWindow.addTabbedWindowSafely(passed, ordered: .above)
                    }
                } else {
                    for passed in tabbedWindows[(selectedIndex + 1)...finalIndex] {
                        tabGroup.removeWindow(passed)
                        selectedWindow.addTabbedWindowSafely(passed, ordered: .below)
                    }
                }

                return
            }
        }

        // Begin a group of window operations to minimize visual updates
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0

        // Remove and re-add the window in the correct position
        tabGroup.removeWindow(selectedWindow)
        targetWindow.addTabbedWindowSafely(selectedWindow, ordered: action.amount < 0 ? .below : .above)

        // Ensure our window remains selected
        selectedWindow.makeKey()

        NSAnimationContext.endGrouping()
    }

    @objc private func onGotoTab(notification: SwiftUI.Notification) {
        guard let surface = notification.object as? Ghostty.SurfaceView,
              let tab = notification.userInfo?[Ghostty.Notification.GotoTabKey]
                as? ghostty_action_goto_tab_e else { return }
        _ = handleGotoTab(from: surface, tab: tab)
    }

    func handleGotoTab(
        from surface: Ghostty.SurfaceView,
        tab: ghostty_action_goto_tab_e
    ) -> Bool {
        guard surface == focusedSurface,
              let window,
              surface.window === window else { return false }
        return selectTab(tab: tab, requireKeyWindow: true)
    }

    /// Switches tabs in the current native tab group following the left rail's
    /// canonical visual order (when vertical tabs are active) rather than raw
    /// `NSWindowTabGroup.windows` creation order, skipping tabs hidden inside
    /// collapsed directory/sub-project groups for both previous/next cycling
    /// and `⌘1…⌘9` navigation. Works regardless of whether focus is currently
    /// inside a terminal surface or a sidebar/overlay view.
    @discardableResult
    func selectTab(
        tab: ghostty_action_goto_tab_e,
        requireKeyWindow: Bool = true
    ) -> Bool {
        guard let window,
              (!requireKeyWindow || window.isKeyWindow),
              let tabGroup = window.tabGroup else { return false }
        let selectedWindow = tabGroup.selectedWindow ?? window
        let visualWindows: [NSWindow]
        let navigableWindows: [NSWindow]
        if usesVerticalTabs,
           let orders = tabsModel?.navigationWindowOrders(),
           orders.visual.contains(where: { $0 === selectedWindow }) {
            visualWindows = orders.visual
            navigableWindows = orders.navigable
        } else {
            visualWindows = tabGroup.windows
            navigableWindows = tabGroup.windows
        }
        guard visualWindows.count > 1 else { return false }

        guard let targetWindow = TerminalTabNavigation.destination(
            requested: tab.rawValue,
            selected: selectedWindow,
            visualOrder: visualWindows,
            navigableOrder: navigableWindows,
            isSame: { $0 === $1 }
        ) else {
            return false
        }

        if targetWindow === selectedWindow {
            guard AdeckDaemonRailWorkspaceStore.shared.isPresentingAdeckDaemon(for: window) else {
                return false
            }
            AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: window)
            acknowledgeVisibleTabAlertsForViewing(assumingActiveApp: true)
            tabsModel?.prepareForPresentation(selectedWindow: targetWindow)
            focusTerminalForTabSwitch(in: targetWindow)
            return true
        }

        AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: window)

        TabSwitchProfiler.shared.beginSwitch(
            source: .keyboardShortcut,
            targetWindowID: ObjectIdentifier(targetWindow)
        )
        let targetController = targetWindow.windowController as? TerminalController
        let wasAlreadyKey = targetWindow.isKeyWindow
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let targetController {
            targetController.acknowledgeVisibleTabAlertsForViewing(assumingActiveApp: true)
            _ = targetController.tabsModel?.prepareForPresentation(selectedWindow: targetWindow)
            TabGroupChromeCoordinatorRegistry.shared.activate(controller: targetController, in: targetWindow)
            targetController.markPendingExplicitTabSwitchFocus()
            targetWindow.layoutIfNeeded()
        }
        targetWindow.makeKeyAndOrderFront(nil)
        if let group = targetWindow.tabGroup,
           let stillSelected = group.selectedWindow,
           stillSelected !== targetWindow,
           let stillController = stillSelected.windowController as? TerminalController {
            TabGroupChromeCoordinatorRegistry.shared.activate(controller: stillController, in: stillSelected)
            stillSelected.layoutIfNeeded()
        }
        CATransaction.commit()
        targetController?.focusTerminalForTabSwitch(in: targetWindow)
        if wasAlreadyKey || !targetWindow.isKeyWindow {
            targetController?.syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)
            targetController?.activatePendingRestorationIfNeeded()
        }
        TabSwitchProfiler.shared.finishIfMatching(windowID: ObjectIdentifier(targetWindow))
        return true
    }

    @objc private func onCloseTab(notification: SwiftUI.Notification) {
        guard let target = notification.object as? Ghostty.SurfaceView else { return }
        guard surfaceTree.contains(target) else { return }
        closeTab(self)
    }

    @objc private func onCloseOtherTabs(notification: SwiftUI.Notification) {
        guard let target = notification.object as? Ghostty.SurfaceView else { return }
        guard surfaceTree.contains(target) else { return }
        closeOtherTabs(self)
    }

    @objc private func onCloseTabsOnTheRight(notification: SwiftUI.Notification) {
        guard let target = notification.object as? Ghostty.SurfaceView else { return }
        guard surfaceTree.contains(target) else { return }
        closeTabsOnTheRight(self)
    }

    @objc private func onCloseWindow(notification: SwiftUI.Notification) {
        guard let target = notification.object as? Ghostty.SurfaceView else { return }
        guard surfaceTree.contains(target) else { return }
        closeWindow(self)
    }

    @objc private func onResetWindowSize(notification: SwiftUI.Notification) {
        guard let target = notification.object as? Ghostty.SurfaceView else { return }
        guard surfaceTree.contains(target) else { return }
        returnToDefaultSize(nil)
    }

    @objc private func onToggleFullscreen(notification: SwiftUI.Notification) {
        guard let target = notification.object as? Ghostty.SurfaceView else { return }
        guard target == self.focusedSurface else { return }

        // Get the fullscreen mode we want to toggle
        let fullscreenMode: FullscreenMode
        if let any = notification.userInfo?[Ghostty.Notification.FullscreenModeKey],
           let mode = any as? FullscreenMode {
            fullscreenMode = mode
        } else {
            Ghostty.logger.warning("no fullscreen mode specified or invalid mode, doing nothing")
            return
        }

        toggleFullscreen(mode: fullscreenMode)
    }

    struct DerivedConfig {
        let backgroundColor: Color
        let macosWindowButtons: Ghostty.MacOSWindowButtons
        let macosTitlebarStyle: Ghostty.Config.MacOSTitlebarStyle
        let macosWindowTabs: Ghostty.Config.MacOSWindowTabs
        let maximize: Bool
        let windowPositionX: Int16?
        let windowPositionY: Int16?

        init() {
            self.backgroundColor = Color(NSColor.windowBackgroundColor)
            self.macosWindowButtons = .visible
            self.macosTitlebarStyle = .default
            self.macosWindowTabs = .default
            self.maximize = false
            self.windowPositionX = nil
            self.windowPositionY = nil
        }

        init(_ config: Ghostty.Config) {
            self.backgroundColor = config.backgroundColor
            self.macosWindowButtons = config.macosWindowButtons
            self.macosTitlebarStyle = config.macosTitlebarStyle
            self.macosWindowTabs = config.macosWindowTabs
            self.maximize = config.maximize
            self.windowPositionX = config.windowPositionX
            self.windowPositionY = config.windowPositionY
        }
    }
}

// MARK: NSMenuItemValidation

extension TerminalController {
    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(newVisualAgentSession):
            return true

        case #selector(toggleVisualAgentView):
            switch visualAgentTitlebarToggleMode {
            case .canSwitchToTerminal:
                item.title = String(localized: "View in Terminal")
                return true
            case .canSwitchToVisual:
                item.title = String(localized: "Open Visual Agent View")
                return true
            case .hidden:
                item.title = String(localized: "View in Terminal")
                return false
            }

        case #selector(resumeLastAgentSession),
             #selector(resumeLastAgentSessionInNewTerminal),
             #selector(resumeLastAgentSessionVisually):
            guard let surface = item.representedObject as? Ghostty.SurfaceView else { return false }
            return AgentSessionActions.resumeLastSessionCommand(for: surface) != nil

        case #selector(closeTabsOnTheRight):
            guard let window, let tabGroup = window.tabGroup else { return false }
            guard let currentIndex = tabGroup.windows.firstIndex(of: window) else { return false }
            return tabGroup.windows.indices.contains { $0 > currentIndex }

        case #selector(returnToDefaultSize):
            guard let window else { return false }

            // Native fullscreen windows can't revert to default size.
            if window.styleMask.contains(.fullScreen) {
                return false
            }

            // If we're fullscreen at all then we can't change size
            if fullscreenStyle?.isFullscreen ?? false {
                return false
            }

            // If our window is already the default size or we don't have a
            // default size, then disable.
            return defaultSize?.isChanged(for: window) ?? false

        default:
            return super.validateMenuItem(item)
        }
    }
}

// MARK: Default Size

extension TerminalController {
    /// The possible default sizes for a terminal. The size can't purely be known as a
    /// window frame because if we set `window-width/height` then it is based
    /// on content size.
    enum DefaultSize {
        /// A frame, set with `window.setFrame`
        case frame(NSRect)

        /// A content size, set with `window.setContentSize`
        case contentIntrinsicSize

        func isChanged(for window: NSWindow) -> Bool {
            switch self {
            case .frame(let rect):
                return window.frame != rect
            case .contentIntrinsicSize:
                guard let view = window.contentView else {
                    return false
                }

                return view.frame.size != view.intrinsicContentSize
            }
        }

        func apply(to window: NSWindow) {
            switch self {
            case .frame(let rect):
                window.setFrame(rect, display: true)
            case .contentIntrinsicSize:
                guard let size = window.contentView?.intrinsicContentSize else {
                    return
                }

                window.setContentSize(size)
                window.constrainToScreen()
            }
        }
    }

    private var defaultSize: DefaultSize? {
        if derivedConfig.maximize, let screen = window?.managedSizingScreen ?? NSScreen.main {
            // Maximize takes priority, we take up the full screen we're on.
            return .frame(screen.visibleFrame)
        } else if focusedSurface?.initialSize != nil {
            // Initial size as requested by the configuration (e.g. `window-width`)
            // takes next priority.
            return .contentIntrinsicSize
        } else {
            return nil
        }
    }
}
