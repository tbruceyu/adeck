#if os(macOS)
import AppKit
import AdeckHUD
import Combine
import SwiftUI
import GhosttyKit

/// Pure AppKit 3-column workspace host view for `TerminalController`.
///
/// Replaces the top-level `NSHostingView<TerminalView>` wrapper per tab with direct
/// AppKit manual layout (`layout()`), eliminating SwiftUI `GeometryReader` / `HStack` /
/// `ZStack` overhead and allowing `TabGroupChromeCoordinator` to reparent the single
/// shared left rail and right sidebar into `leadingRailSlot` / `trailingSidebarSlot`
/// on tab switches with zero view-tree reconstruction or PTY reflow.
@MainActor
final class TerminalWorkspaceHostView: NSView {
    /// Strongly retains the owning `TerminalController` while this host view
    /// is installed in `window.contentView` (matching the prior SwiftUI
    /// `TerminalView` ownership model so AppKit's weak `NSWindow.windowController`
    /// never deallocates a live terminal window's controller). Cleared in
    /// `teardown()` when the window closes; `TerminalController.workspaceHostView`
    /// is `weak` so there is no retain cycle.
    private var controller: TerminalController?
    private let ghostty: Ghostty.App

    /// Slot into which `TabGroupChromeCoordinator` mounts the shared Left Rail.
    let leadingRailSlot = NSView(frame: .zero)
    /// Slot holding this tab's center terminal / embedded tool deck. Uses flipped
    /// top-left coordinates so optional banners stack cleanly above the split tree.
    let centerWorkspaceSlot: NSView = FlippedWorkspaceSlotView(frame: .zero)
    /// Slot holding the full-page Visual Agent canvas (creation or live session)
    /// when this tab hides its native terminal canvas.
    let visualAgentSlot = NSView(frame: .zero)
    /// Slot into which `TabGroupChromeCoordinator` mounts the shared Right Sidebar.
    let trailingSidebarSlot = NSView(frame: .zero)
    /// Overlay slot hosting the shared warm AdeckDaemon inline session when active.
    let adeckDaemonSlot = NSView(frame: .zero)

    private let leadingDivider = SidebarResizeDividerNSView(frame: .zero)
    private let trailingDivider = SidebarResizeDividerNSView(frame: .zero)
    private let drawerDivider = SidebarResizeDividerNSView(frame: .zero)
    private let collapsedLeadingHairline = NSView(frame: .zero)
    private let collapsedTrailingHairline = NSView(frame: .zero)

    /// Pure AppKit split-tree view used on the fast path when no embedded tool tabs
    /// are open (bypassing the 3,800-line SwiftUI `EmbeddedToolTabSplitWorkspaceView`).
    private var pureSplitTreeView: TerminalSplitTreeNSView?
    private var debugBannerHostingView: NSHostingView<DebugBuildWarningView>?
    private var restorationPlaceholderHostingView: NSHostingView<TerminalRestorationPlaceholderRootView>?

    /// Fallback center hosting view mounted ONLY while `EmbeddedToolTabDeck` has
    /// open tool tabs or split tool groups.
    private var centerHostingView: NSHostingView<TerminalCenterCanvasRootView>?
    private let centerState = TerminalCenterCanvasState()
    private var isToolDeckActive = false

    /// Observed focused-surface pwd/cellSize subscriptions when running on the pure AppKit fast path.
    private var surfacePropertyCancellables: Set<AnyCancellable> = []
    private var observedSurfaceID: UUID?

    /// Lazily instantiated overlays — zero memory or layout overhead when dismissed.
    private var visualAgentHostingView: NSHostingView<TerminalVisualAgentRootView>?
    private var visualAgentOverlayState: TerminalVisualAgentOverlayState?
    private var currentVisualAgentPresentation: TerminalVisualAgentPresentation?

    private var drawerContainerView: NSView?
    private var drawerHostingView: NSHostingView<TerminalDrawerOverlayRootView>?
    private var drawerOverlayState: TerminalDrawerOverlayState?
    private var currentDrawerID: String?

    private var commandPaletteHostingView: NSHostingView<TerminalCommandPaletteOverlayRootView>?
    private var updateOverlayHostingView: NSHostingView<UpdateOverlay>?
    private var floatingBubbleHostView: FloatingBubbleOverlayHostView?
    private var commandShortcutBarHostingView: CommandShortcutPassthroughHostingView<MainWindowCommandShortcutBarView>?
    private let commandShortcutBarState = MainWindowCommandShortcutBarState()
    private var hasCommandKeyMonitorLease = false

    private var liveLeftWidth: Double?
    private var liveRightWidth: Double?
    private var liveDrawerWidth: Double?
    private var activeResizeSources: Set<String> = []
    private var isAdeckDaemonVisible = false
    private var lastResolvedSidebarRootPath: String?

    private var cancellables: Set<AnyCancellable> = []
    private var focusObserver: NSObjectProtocol?
    private var userDefaultsObserver: NSObjectProtocol?

    init(controller: TerminalController, ghostty: Ghostty.App) {
        self.controller = controller
        self.ghostty = ghostty
        super.init(frame: .zero)

        wantsLayer = true
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .vertical)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        setupSlots()
        setupDividers()
        setupCenterCanvas(controller: controller)
        setupObservers(controller: controller)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if hasCommandKeyMonitorLease {
            Task { @MainActor in
                CommandKeyMonitor.shared.release()
            }
        }
        if let focusObserver {
            NotificationCenter.default.removeObserver(focusObserver)
        }
        if let userDefaultsObserver {
            NotificationCenter.default.removeObserver(userDefaultsObserver)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            if !hasCommandKeyMonitorLease {
                hasCommandKeyMonitorLease = true
                CommandKeyMonitor.shared.acquire()
            }
            syncCommandShortcutBar()
        } else if hasCommandKeyMonitorLease {
            hasCommandKeyMonitorLease = false
            CommandKeyMonitor.shared.release()
            commandShortcutBarState.isVisible = false
        }
    }

    override var isFlipped: Bool { true }

    var resolvedSidebarSurface: Ghostty.SurfaceView? {
        centerState.lastFocusedSurface?.value ?? controller?.focusedSurface ?? controller?.surfaceTree.first
    }

    var resolvedSidebarRootURL: URL? {
        let url = WorkspaceTargetResolver.canonicalLocalDirectoryURL(
            for: resolvedSidebarSurface,
            deferredWorkingDirectory: controller?.deferredWorkingDirectory,
            preferredLogical: lastResolvedSidebarRootPath
        )
        lastResolvedSidebarRootPath = url?.path
        return url
    }

    func setAdeckDaemonOverlayVisible(_ visible: Bool) {
        if isAdeckDaemonVisible == visible {
            if visible {
                if adeckDaemonSlot.frame.isEmpty {
                    needsLayout = true
                }
                BaseTerminalController.restoreWincRenderBuffers(in: adeckDaemonSlot)
            }
            return
        }
        isAdeckDaemonVisible = visible
        adeckDaemonSlot.isHidden = !visible
        let showsVisualAgent = shouldDisplayVisualAgentCanvas()
        visualAgentSlot.isHidden = visible || !showsVisualAgent
        centerWorkspaceSlot.isHidden = visible || showsVisualAgent
        // Keep the shared Right Sidebar visible in both Terminal and Bot modes
        // (Bot mode scopes the sidebar tabs to File Tree and Git Changes).
        trailingSidebarSlot.isHidden = false
        trailingDivider.isHidden = !(controller?.rightSidebarIsExpanded ?? true)
        collapsedTrailingHairline.isHidden = (controller?.rightSidebarIsExpanded ?? true)
        drawerContainerView?.isHidden = visible
        drawerDivider.isHidden = visible || drawerContainerView == nil

        if visible,
           let window = self.window,
           window.firstResponder is Ghostty.SurfaceView {
            window.makeFirstResponder(window.contentView)
        }

        if visible {
            controller?.syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)
            BaseTerminalController.restoreWincRenderBuffers(in: adeckDaemonSlot)
        } else {
            controller?.syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)
            if showsVisualAgent {
                BaseTerminalController.restoreWincRenderBuffers(in: visualAgentSlot)
            } else if let surface = resolvedSidebarSurface,
                      let window = self.window,
                      window.isKeyWindow {
                if window.firstResponder !== surface {
                    window.makeFirstResponder(surface)
                }
                controller?.syncFocusToSurfaceTree()
            }
        }
        needsLayout = true
        scheduleCommandShortcutBarRefreshIfVisible()
        syncFloatingBubbleOverlay(FloatingBubbleCoordinator.shared.activePresentation)
        FloatingBubbleCoordinator.shared.evaluate(for: window)
    }

    var isShowingVisualAgentCanvas: Bool {
        shouldDisplayVisualAgentCanvas()
    }

    var hasMountedVisualAgentHostingViewForTesting: Bool {
        visualAgentHostingView != nil
    }

    var isUsingPureAppKitCenterFastPath: Bool {
        !isToolDeckActive && pureSplitTreeView != nil
    }

    var activeSplitTreeNSView: TerminalSplitTreeNSView? {
        pureSplitTreeView
    }

    /// Releases all subscriptions and lazy overlays before the window closes.
    func teardown() {
        cancellables.removeAll()
        surfacePropertyCancellables.removeAll()
        if let focusObserver {
            NotificationCenter.default.removeObserver(focusObserver)
            self.focusObserver = nil
        }
        if let userDefaultsObserver {
            NotificationCenter.default.removeObserver(userDefaultsObserver)
            self.userDefaultsObserver = nil
        }
        if hasCommandKeyMonitorLease {
            hasCommandKeyMonitorLease = false
            CommandKeyMonitor.shared.release()
        }
        commandShortcutBarState.isVisible = false
        commandShortcutBarHostingView?.removeFromSuperview()
        commandShortcutBarHostingView = nil
        dismissVisualAgentImmediately()
        dismissDrawerImmediately()
        commandPaletteHostingView?.removeFromSuperview()
        commandPaletteHostingView = nil
        updateOverlayHostingView?.removeFromSuperview()
        updateOverlayHostingView = nil
        floatingBubbleHostView?.removeFromSuperview()
        floatingBubbleHostView = nil
        teardownPureCenterFastPath()
        centerHostingView?.removeFromSuperview()
        centerHostingView = nil
        controller = nil
    }

    // MARK: - Setup

    private func setupSlots() {
        for slot in [leadingRailSlot, centerWorkspaceSlot, visualAgentSlot, trailingSidebarSlot, adeckDaemonSlot] {
            slot.wantsLayer = true
            addSubview(slot)
        }
        centerWorkspaceSlot.clipsToBounds = true
        visualAgentSlot.isHidden = true
        adeckDaemonSlot.isHidden = true

        for hairline in [collapsedLeadingHairline, collapsedTrailingHairline] {
            hairline.wantsLayer = true
            hairline.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.09).cgColor
            addSubview(hairline)
        }
    }

    private func setupDividers() {
        leadingDivider.onDragStateChange = { [weak self] dragging in
            guard let self else { return }
            self.setLayoutResizing(dragging, source: "leftSidebar")
            if !dragging, let committed = self.liveLeftWidth {
                UserDefaults.standard.set(committed, forKey: VerticalTabRailLayout.widthDefaultsKey)
                self.liveLeftWidth = nil
                self.needsLayout = true
            }
        }
        leadingDivider.onDragPointerX = { [weak self] pointerX in
            guard let self else { return }
            self.liveLeftWidth = VerticalTabRailLayout.dragWidth(
                pointerX: pointerX,
                containerWidth: self.bounds.width,
                handleHalfWidth: 0
            )
            self.needsLayout = true
        }
        addSubview(leadingDivider)

        trailingDivider.onDragStateChange = { [weak self] dragging in
            guard let self else { return }
            self.setLayoutResizing(dragging, source: "rightSidebar")
            if !dragging, let committed = self.liveRightWidth {
                UserDefaults.standard.set(committed, forKey: RightSidebarLayout.widthDefaultsKey)
                self.liveRightWidth = nil
                self.needsLayout = true
            }
        }
        trailingDivider.onDragPointerX = { [weak self] pointerX in
            guard let self else { return }
            let showsLeft = self.ghostty.config.macosWindowTabs == .left
            let leadingOccupied = showsLeft ? self.currentLeftTotalWidth : 0
            self.liveRightWidth = RightSidebarLayout.dragWidth(
                pointerX: pointerX,
                containerWidth: self.bounds.width,
                leadingOccupiedWidth: leadingOccupied,
                handleHalfWidth: 0
            )
            self.needsLayout = true
        }
        addSubview(trailingDivider)

        drawerDivider.isHidden = true
        drawerDivider.onDragStateChange = { [weak self] dragging in
            guard let self else { return }
            if !dragging, let committed = self.liveDrawerWidth {
                UserDefaults.standard.set(committed, forKey: "agentSessionDrawerWidth")
                self.liveDrawerWidth = nil
                self.needsLayout = true
            }
        }
        drawerDivider.onDragPointerX = { [weak self] pointerX in
            guard let self else { return }
            let leadingOccupied = self.showsLeftRail ? self.currentLeftTotalWidth : 0
            let available = max(0, Double(self.bounds.width - leadingOccupied))
            let maxAllowed = max(360.0, available - 120.0)
            let upper = min(860.0, maxAllowed)
            let lower = min(440.0, upper)
            let proposed = Double(self.bounds.width - pointerX)
            self.liveDrawerWidth = min(max(proposed, lower), upper)
            self.needsLayout = true
        }
        addSubview(drawerDivider)
    }

    private func setupCenterCanvas(controller: TerminalController) {
        if let initialSurface = controller.focusedSurface ?? controller.surfaceTree.root?.leaves().first {
            centerState.lastFocusedSurface = Weak(initialSurface)
            bindFocusedSurfaceProperties(initialSurface)
        }
        syncCenterWorkspaceMode(controller: controller)
    }

    private func syncCenterWorkspaceMode(
        controller: TerminalController,
        groupsOverride: [UUID: EmbeddedToolTabGroup]? = nil,
        layoutOverride: EmbeddedToolTabLayoutNode? = nil
    ) {
        let deck = controller.embeddedToolDeck
        let hasOpenTabs: Bool = {
            if let groupsOverride {
                return groupsOverride.values.contains { !$0.tabIDs.isEmpty }
            }
            return deck.hasOpenTabs
        }()
        let isSplit = (layoutOverride ?? deck.layout).isSplit
        let needsToolDeck = hasOpenTabs || isSplit
        if needsToolDeck {
            if !isToolDeckActive || centerHostingView == nil {
                isToolDeckActive = true
                teardownPureCenterFastPath()
                mountToolDeckCenterView(controller: controller)
                layoutCenterSubtreeIfNeeded()
            }
        } else {
            if isToolDeckActive || pureSplitTreeView == nil {
                let wasToolDeckActive = isToolDeckActive
                let priorTerminalResponder = window?.firstResponder as? Ghostty.SurfaceView
                isToolDeckActive = false
                centerHostingView?.removeFromSuperview()
                centerHostingView = nil
                mountPureCenterFastPath(controller: controller)
                // Lay out the freshly mounted pure AppKit split tree synchronously
                // so `SurfaceScrollView` re-attaches `SurfaceView` to `window`
                // before `EmbeddedToolTabDeck.closeTab` restores occlusion and focus.
                pureSplitTreeView?.layoutSubtreeIfNeeded()
                if wasToolDeckActive {
                    controller.syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)
                    if let priorTerminalResponder,
                       priorTerminalResponder.window === window,
                       controller.surfaceTree.contains(priorTerminalResponder),
                       window?.firstResponder !== priorTerminalResponder {
                        window?.makeFirstResponder(priorTerminalResponder)
                    }
                }
            } else {
                syncPureCenterFastPath(controller: controller)
            }
        }
        needsLayout = true
        scheduleCommandShortcutBarRefreshIfVisible()
        syncFloatingBubbleOverlay(FloatingBubbleCoordinator.shared.activePresentation)
        FloatingBubbleCoordinator.shared.evaluate(for: window)
    }

    private func mountPureCenterFastPath(controller: TerminalController) {
        let splitView = TerminalSplitTreeNSView(ghostty: ghostty)
        splitView.onSplitOperation = { [weak controller] op in
            controller?.performSplitAction(op)
        }
        splitView.onResizeStateChange = { [weak self] active, source in
            self?.setLayoutResizing(active, source: source)
        }
        splitView.onPaneActivate = { [weak self] surface in
            self?.handleSplitPaneActivated(surface)
        }
        splitView.onPaneReturnToTerminal = { [weak controller] surface in
            controller?.dismissPaneVisualAgentSession(forSurfaceID: surface.id, focusTerminal: true)
        }
        splitView.onPaneStartNewSession = { [weak controller] binding in
            guard let controller else { return }
            let dir = binding.workingDirectory
                ?? VisualAgentSessionLauncher.defaultWorkingDirectory(anchorWindow: controller.window)
            let draft = VisualAgentCreationDraft(
                workingDirectory: dir,
                selectedAgentID: VisualAgentPreferences.preferredAgentID(explicit: binding.record.source.id)
            )
            controller.presentVisualAgentCreation(draft)
        }
        centerWorkspaceSlot.addSubview(splitView)
        pureSplitTreeView = splitView

        if Ghostty.info.mode == GHOSTTY_BUILD_MODE_DEBUG || Ghostty.info.mode == GHOSTTY_BUILD_MODE_RELEASE_SAFE {
            let banner = NSHostingView(rootView: DebugBuildWarningView())
            centerWorkspaceSlot.addSubview(banner)
            debugBannerHostingView = banner
        }

        syncPureCenterFastPath(controller: controller)
    }

    private func syncPureCenterFastPath(
        controller: TerminalController,
        treeOverride: SplitTree<Ghostty.SurfaceView>? = nil,
        paneVisualSessionsOverride: [UUID: VisualAgentSessionBinding]? = nil
    ) {
        let tree = treeOverride ?? controller.surfaceTree
        let currentFocused = centerState.lastFocusedSurface?.value
        if currentFocused == nil || !(currentFocused.map { tree.contains($0) } ?? false) {
            let seed: Ghostty.SurfaceView? = {
                if let focused = controller.focusedSurface, tree.contains(focused) {
                    return focused
                }
                return tree.root?.leaves().first
            }()
            centerState.lastFocusedSurface = seed.map(Weak.init)
            if let seed {
                if controller.focusedSurface !== seed {
                    controller.focusedSurfaceDidChange(to: seed)
                }
                bindFocusedSurfaceProperties(seed)
            } else {
                bindFocusedSurfaceProperties(nil)
            }
        }
        pureSplitTreeView?.update(
            tree: tree,
            lastFocusedSurface: centerState.lastFocusedSurface,
            isInteractiveResizing: centerState.isInteractiveResizing,
            paneVisualSessions: paneVisualSessionsOverride ?? controller.paneVisualAgentSessions
        )
        syncRestorationPlaceholderOverlay(isRestoring: controller.terminalIsRestoring)
        layoutPureCenterSubtreeIfNeeded()
        needsLayout = true
    }

    /// Synchronizes split-pane focus, surface property bindings, and the shared
    /// right sidebar when `TerminalController` updates `focusedSurface` outside
    /// a terminal `becomeFirstResponder` notification (for example per-pane
    /// Visual Agent switching or keyboard split navigation into a Visual Agent pane).
    func syncFocusedSurface(_ surface: Ghostty.SurfaceView?) {
        guard let controller else { return }
        let resolved: Ghostty.SurfaceView? = {
            if let surface, controller.surfaceTree.contains(surface) {
                return surface
            }
            return nil
        }()
        guard centerState.lastFocusedSurface?.value !== resolved else { return }
        centerState.lastFocusedSurface = resolved.map(Weak.init)
        bindFocusedSurfaceProperties(resolved)
        if !isToolDeckActive {
            syncPureCenterFastPath(controller: controller)
        }
        notifyRightSidebarContextChanged(
            surfaceOverride: resolved,
            useSurfaceOverride: true
        )
        scheduleCommandShortcutBarRefreshIfVisible()
    }

    private func handleSplitPaneActivated(_ surface: Ghostty.SurfaceView) {
        guard let controller, controller.surfaceTree.contains(surface) else { return }
        let changed = centerState.lastFocusedSurface?.value !== surface
            || controller.focusedSurface !== surface
        guard changed else { return }
        centerState.lastFocusedSurface = Weak(surface)
        controller.focusedSurfaceDidChange(to: surface)
        bindFocusedSurfaceProperties(surface)
        if !isToolDeckActive {
            syncPureCenterFastPath(controller: controller)
        }
        notifyRightSidebarContextChanged(
            surfaceOverride: surface,
            useSurfaceOverride: true
        )
    }

    private func teardownPureCenterFastPath() {
        restorationPlaceholderHostingView?.removeFromSuperview()
        restorationPlaceholderHostingView = nil
        debugBannerHostingView?.removeFromSuperview()
        debugBannerHostingView = nil
        pureSplitTreeView?.teardown()
        pureSplitTreeView?.removeFromSuperview()
        pureSplitTreeView = nil
    }

    private func mountToolDeckCenterView(controller: TerminalController) {
        let rootView = TerminalCenterCanvasRootView(
            ghostty: ghostty,
            viewModel: controller,
            delegate: controller,
            state: centerState,
            onResizeStateChange: { [weak self] active, source in
                self?.setLayoutResizing(active, source: source)
            },
            onFocusedSurfaceChanged: { [weak self] _ in
                self?.notifyRightSidebarContextChanged()
            }
        )
        let hosting = NSHostingView(rootView: rootView)
        hosting.sizingOptions = []
        hosting.setContentHuggingPriority(.defaultLow, for: .horizontal)
        hosting.setContentHuggingPriority(.defaultLow, for: .vertical)
        hosting.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hosting.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        hosting.frame = centerWorkspaceSlot.bounds
        centerWorkspaceSlot.addSubview(hosting)
        centerHostingView = hosting
    }

    private func syncRestorationPlaceholderOverlay(isRestoring: Bool) {
        guard !isToolDeckActive else {
            restorationPlaceholderHostingView?.removeFromSuperview()
            restorationPlaceholderHostingView = nil
            return
        }
        if isRestoring {
            if restorationPlaceholderHostingView == nil, let controller {
                let hosting = NSHostingView(rootView: TerminalRestorationPlaceholderRootView(
                    backgroundColor: ghostty.config.backgroundColor,
                    onAppear: { [weak controller] in
                        controller?.restorationPlaceholderDidAppear()
                    },
                    onDisappear: { [weak controller] in
                        controller?.restorationPlaceholderDidDisappear()
                    }
                ))
                centerWorkspaceSlot.addSubview(hosting)
                restorationPlaceholderHostingView = hosting
                needsLayout = true
            }
        } else {
            restorationPlaceholderHostingView?.removeFromSuperview()
            restorationPlaceholderHostingView = nil
        }
    }

    private func bindFocusedSurfaceProperties(_ surface: Ghostty.SurfaceView?) {
        let nextID = surface?.id
        guard nextID != observedSurfaceID else { return }
        observedSurfaceID = nextID
        lastResolvedSidebarRootPath = nil
        surfacePropertyCancellables.removeAll()
        guard let surface else { return }

        surface.$pwd
            .dropFirst()
            .sink { [weak self, weak surface] rawPwd in
                guard let self, let controller = self.controller else { return }
                let sidebarURL = WorkspaceTargetResolver.localDirectoryURL(
                    for: surface,
                    reportedOverride: rawPwd,
                    useReportedOverride: true,
                    preferredLogical: self.lastResolvedSidebarRootPath
                )
                let fallbackURL = rawPwd.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
                let url = sidebarURL ?? fallbackURL
                self.lastResolvedSidebarRootPath = url?.path
                controller.pwdDidChange(to: url)
                self.notifyRightSidebarContextChanged(
                    rootURLOverride: url,
                    useRootURLOverride: true
                )
                if let surface {
                    self.refreshFloatingBubbleSurfaceSignals(for: surface)
                }
            }
            .store(in: &surfacePropertyCancellables)

        surface.$title
            .dropFirst()
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self, weak surface] _ in
                guard let self, let surface else { return }
                self.refreshFloatingBubbleSurfaceSignals(for: surface)
            }
            .store(in: &surfacePropertyCancellables)

        refreshFloatingBubbleSurfaceSignals(for: surface)

        surface.$cellSize
            .dropFirst()
            .sink { [weak self] size in
                guard let self, let controller = self.controller else { return }
                controller.cellSizeDidChange(to: size)
            }
            .store(in: &surfacePropertyCancellables)
    }

    private func setupObservers(controller: TerminalController) {
        controller.$rightSidebarIsExpanded
            .removeDuplicates()
            .sink { [weak self] isExpanded in
                guard let self else { return }
                self.needsLayout = true
                self.notifyRightSidebarContextChanged(isExpandedOverride: isExpanded)
            }
            .store(in: &cancellables)

        controller.$rightSidebarSelectedModule
            .removeDuplicates()
            .sink { [weak self] selectedModule in
                self?.notifyRightSidebarContextChanged(selectedModuleOverride: selectedModule)
            }
            .store(in: &cancellables)

        // Note: Combine `@Published` emits in `willSet` before `controller.surfaceTree`
        // is mutated. Always consume the emitted `newTree` directly rather than reading
        // `controller.surfaceTree`, otherwise restored tabs and splits stay 1 update behind.
        controller.$surfaceTree
            .sink { [weak self] newTree in
                guard let self, let controller = self.controller else { return }
                if let surface = controller.focusedSurface, newTree.contains(surface) {
                    self.centerState.lastFocusedSurface = Weak(surface)
                    self.bindFocusedSurfaceProperties(surface)
                } else if let current = self.centerState.lastFocusedSurface?.value,
                          !newTree.contains(current) {
                    let fallback = newTree.root?.leaves().first
                    self.centerState.lastFocusedSurface = fallback.map(Weak.init)
                    self.bindFocusedSurfaceProperties(fallback)
                } else if self.centerState.lastFocusedSurface?.value == nil,
                          let fallback = newTree.root?.leaves().first {
                    self.centerState.lastFocusedSurface = Weak(fallback)
                    self.bindFocusedSurfaceProperties(fallback)
                }
                if !self.isToolDeckActive {
                    self.syncPureCenterFastPath(controller: controller, treeOverride: newTree)
                }
                let resolvedSurface = self.centerState.lastFocusedSurface?.value
                    ?? (controller.focusedSurface.flatMap { newTree.contains($0) ? $0 : nil })
                    ?? newTree.first
                self.notifyRightSidebarContextChanged(
                    surfaceOverride: resolvedSurface,
                    useSurfaceOverride: true
                )
                self.scheduleCommandShortcutBarRefreshIfVisible()
            }
            .store(in: &cancellables)

        controller.$terminalIsRestoring
            .removeDuplicates()
            .sink { [weak self] restoring in
                self?.syncRestorationPlaceholderOverlay(isRestoring: restoring)
            }
            .store(in: &cancellables)

        controller.embeddedToolDeck.$groups
            .sink { [weak self] newGroups in
                guard let self, let controller = self.controller else { return }
                self.syncCenterWorkspaceMode(controller: controller, groupsOverride: newGroups)
                self.updateVisualAgentSlotVisibility(groupsOverride: newGroups)
                self.scheduleCommandShortcutBarRefreshIfVisible()
                self.syncFloatingBubbleOverlay(FloatingBubbleCoordinator.shared.activePresentation)
                FloatingBubbleCoordinator.shared.evaluate(for: self.window)
            }
            .store(in: &cancellables)

        controller.embeddedToolDeck.$layout
            .sink { [weak self] newLayout in
                guard let self, let controller = self.controller else { return }
                self.syncCenterWorkspaceMode(controller: controller, layoutOverride: newLayout)
                self.scheduleCommandShortcutBarRefreshIfVisible()
            }
            .store(in: &cancellables)

        controller.$visualAgentPresentation
            .sink { [weak self] presentation in
                self?.syncVisualAgentOverlay(presentation)
                self?.scheduleCommandShortcutBarRefreshIfVisible()
                self?.syncFloatingBubbleOverlay(FloatingBubbleCoordinator.shared.activePresentation)
                FloatingBubbleCoordinator.shared.evaluate(for: self?.window)
            }
            .store(in: &cancellables)

        // Note: Combine `@Published` emits in `willSet` before
        // `controller.paneVisualAgentSessions` is mutated. Always consume
        // `newSessions` directly rather than reading the stale stored property.
        controller.$paneVisualAgentSessions
            .sink { [weak self] newSessions in
                guard let self, let controller = self.controller else { return }
                var focusChanged = false
                if let focused = controller.focusedSurface,
                   controller.surfaceTree.contains(focused),
                   self.centerState.lastFocusedSurface?.value !== focused {
                    self.centerState.lastFocusedSurface = Weak(focused)
                    self.bindFocusedSurfaceProperties(focused)
                    focusChanged = true
                }
                if !self.isToolDeckActive {
                    self.syncPureCenterFastPath(
                        controller: controller,
                        paneVisualSessionsOverride: newSessions
                    )
                }
                if focusChanged {
                    self.notifyRightSidebarContextChanged(
                        surfaceOverride: self.centerState.lastFocusedSurface?.value,
                        useSurfaceOverride: true
                    )
                }
                self.scheduleCommandShortcutBarRefreshIfVisible()
            }
            .store(in: &cancellables)

        ExperimentalFeaturesSettings.shared.$splitPaneVisualAgentEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard !enabled, let controller = self?.controller else { return }
                controller.dismissAllPaneVisualAgentSessions(focusTerminal: false)
            }
            .store(in: &cancellables)

        controller.$agentSessionDrawer
            .sink { [weak self] presentation in
                self?.syncDrawerOverlay(presentation)
                self?.scheduleCommandShortcutBarRefreshIfVisible()
                self?.syncFloatingBubbleOverlay(FloatingBubbleCoordinator.shared.activePresentation)
                FloatingBubbleCoordinator.shared.evaluate(for: self?.window)
            }
            .store(in: &cancellables)

        controller.$commandPaletteIsShowing
            .removeDuplicates()
            .sink { [weak self] showing in
                self?.syncCommandPaletteOverlay(showing)
                self?.scheduleCommandShortcutBarRefreshIfVisible()
                self?.syncFloatingBubbleOverlay(FloatingBubbleCoordinator.shared.activePresentation)
                FloatingBubbleCoordinator.shared.evaluate(for: self?.window)
            }
            .store(in: &cancellables)

        controller.$updateOverlayIsVisible
            .removeDuplicates()
            .sink { [weak self] visible in
                self?.syncUpdateOverlay(visible)
                self?.scheduleCommandShortcutBarRefreshIfVisible()
                self?.syncFloatingBubbleOverlay(FloatingBubbleCoordinator.shared.activePresentation)
            }
            .store(in: &cancellables)

        FloatingBubbleCoordinator.shared.$activePresentation
            .sink { [weak self] presentation in
                self?.syncFloatingBubbleOverlay(presentation)
            }
            .store(in: &cancellables)

        CommandKeyMonitor.shared.$isCommandHintBarVisible
            .removeDuplicates()
            .sink { [weak self] visible in
                self?.syncCommandShortcutBar(isHintBarVisibleOverride: visible)
                self?.syncFloatingBubbleOverlay(FloatingBubbleCoordinator.shared.activePresentation)
            }
            .store(in: &cancellables)

        CommandKeyMonitor.shared.$activeKeyScope
            .removeDuplicates()
            .sink { [weak self] scope in
                self?.syncCommandShortcutBar(activeKeyScopeOverride: scope)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .ghosttyConfigDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleCommandShortcutBarRefreshIfVisible()
            }
            .store(in: &cancellables)

        LeftSidebarVisibility.shared.$isExpanded
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.needsLayout = true
            }
            .store(in: &cancellables)

        AdeckDaemonRailWorkspaceStore.shared.$presentedConversationByScope
            .sink { [weak self] presentedByScope in
                self?.syncAdeckDaemonState(presentedByScopeOverride: presentedByScope)
            }
            .store(in: &cancellables)

        ExperimentalFeaturesSettings.shared.$adeckDaemonEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                self?.syncAdeckDaemonState(adeckDaemonEnabledOverride: enabled)
            }
            .store(in: &cancellables)

        focusObserver = NotificationCenter.default.addObserver(
            forName: .ghosttySurfaceDidBecomeFocused,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let surface = note.object as? Ghostty.SurfaceView else { return }
            MainActor.assumeIsolated {
                guard let self, let controller = self.controller,
                      controller.surfaceTree.contains(surface) else { return }
                self.centerState.lastFocusedSurface = Weak(surface)
                controller.focusedSurfaceDidChange(to: surface)
                self.bindFocusedSurfaceProperties(surface)
                if !self.isToolDeckActive {
                    self.syncPureCenterFastPath(controller: controller)
                }
                self.notifyRightSidebarContextChanged()
                self.scheduleCommandShortcutBarRefreshIfVisible()
            }
        }

        userDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.needsLayout = true
            }
        }
    }

    // MARK: - Layout

    private var showsLeftRail: Bool {
        ghostty.config.macosWindowTabs == .left
    }

    private var leftExpanded: Bool {
        LeftSidebarVisibility.shared.isExpanded
    }

    private var rightExpanded: Bool {
        controller?.rightSidebarIsExpanded ?? true
    }

    private var currentLeftContentWidth: CGFloat {
        guard showsLeftRail else { return 0 }
        let preferred = liveLeftWidth
            ?? (UserDefaults.standard.object(forKey: VerticalTabRailLayout.widthDefaultsKey) as? Double)
            ?? VerticalTabRailLayout.defaultWidth
        return CGFloat(VerticalTabRailLayout.width(isExpanded: leftExpanded, preferredWidth: preferred))
    }

    private var currentLeftTotalWidth: CGFloat {
        guard showsLeftRail else { return 0 }
        return currentLeftContentWidth + 1
    }

    private var currentRightContentWidth: CGFloat {
        let preferred = liveRightWidth
            ?? (UserDefaults.standard.object(forKey: RightSidebarLayout.widthDefaultsKey) as? Double)
            ?? RightSidebarLayout.defaultWidth
        return RightSidebarLayout.contentWidth(isExpanded: rightExpanded, preferredWidth: preferred)
    }

    private var currentRightTotalWidth: CGFloat {
        currentRightContentWidth + 1
    }

    override func layout() {
        super.layout()

        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        let dividerHitW = SidebarResizeDividerNSView.hitWidth
        let dividerHalf = floor(dividerHitW * 0.5)

        var centerMinX: CGFloat = 0
        if showsLeftRail {
            let railW = min(currentLeftContentWidth, max(0, w - 120))
            leadingRailSlot.isHidden = false
            leadingRailSlot.frame = CGRect(x: 0, y: 0, width: railW, height: h)

            if leftExpanded {
                leadingDivider.isHidden = false
                collapsedLeadingHairline.isHidden = true
                // Overlay the 7pt hit target directly on the seam (railW) so no
                // hollow dark slit appears between the rail and terminal.
                leadingDivider.frame = CGRect(
                    x: railW - dividerHalf,
                    y: 0,
                    width: dividerHitW,
                    height: h
                )
                centerMinX = railW
            } else {
                leadingDivider.isHidden = true
                collapsedLeadingHairline.isHidden = false
                collapsedLeadingHairline.frame = CGRect(x: railW, y: 0, width: 1, height: h)
                centerMinX = railW + 1
            }
        } else {
            leadingRailSlot.isHidden = true
            leadingDivider.isHidden = true
            collapsedLeadingHairline.isHidden = true
        }

        let rightW = min(currentRightContentWidth, max(0, w - centerMinX - 120))
        let rightX = max(centerMinX, w - rightW)

        trailingSidebarSlot.isHidden = false
        trailingSidebarSlot.frame = CGRect(x: rightX, y: 0, width: rightW, height: h)

        let centerFrame: CGRect
        if rightExpanded {
            trailingDivider.isHidden = false
            collapsedTrailingHairline.isHidden = true
            trailingDivider.frame = CGRect(
                x: rightX - dividerHalf,
                y: 0,
                width: dividerHitW,
                height: h
            )
            centerFrame = CGRect(x: centerMinX, y: 0, width: max(0, rightX - centerMinX), height: h)
        } else {
            trailingDivider.isHidden = true
            collapsedTrailingHairline.isHidden = false
            let seamX = max(centerMinX, rightX - 1)
            collapsedTrailingHairline.frame = CGRect(x: seamX, y: 0, width: 1, height: h)
            centerFrame = CGRect(x: centerMinX, y: 0, width: max(0, seamX - centerMinX), height: h)
        }

        if isAdeckDaemonVisible {
            adeckDaemonSlot.frame = centerFrame
            visualAgentSlot.isHidden = true
            centerWorkspaceSlot.isHidden = true
        } else {
            // Always lay out `centerWorkspaceSlot` at the full center frame even when
            // visually hidden behind Visual Agent Mode so the backing PTY maintains
            // accurate columns/rows and reveals with zero reflow jump.
            centerWorkspaceSlot.frame = centerFrame
            layoutCenterSubtreeIfNeeded()

            let showsVisualAgent = shouldDisplayVisualAgentCanvas()
            centerWorkspaceSlot.isHidden = showsVisualAgent
            visualAgentSlot.isHidden = !showsVisualAgent
            if showsVisualAgent {
                visualAgentSlot.frame = centerFrame
                if let hosting = visualAgentHostingView, hosting.frame != visualAgentSlot.bounds {
                    hosting.frame = visualAgentSlot.bounds
                }
            }
        }

        if let drawer = drawerContainerView, !drawer.isHidden {
            let available = max(0, w - centerMinX)
            let preferred = liveDrawerWidth
                ?? (UserDefaults.standard.object(forKey: "agentSessionDrawerWidth") as? Double)
                ?? 680
            let maxAllowed = max(360, Double(available) - 120)
            let upper = min(860.0, maxAllowed)
            let lower = min(440.0, upper)
            let drawerW = CGFloat(min(max(preferred, lower), upper))
            let drawerX = max(centerMinX, w - drawerW)
            drawer.frame = CGRect(x: drawerX, y: 0, width: drawerW, height: h)
            drawerOverlayState?.update(width: drawerW, containerWidth: w)
            drawerDivider.isHidden = false
            drawerDivider.frame = CGRect(
                x: drawerX - floor(SidebarResizeDividerNSView.hitWidth * 0.5),
                y: 0,
                width: SidebarResizeDividerNSView.hitWidth,
                height: h
            )
        } else {
            drawerDivider.isHidden = true
        }

        if let palette = commandPaletteHostingView {
            palette.frame = centerWorkspaceSlot.frame
        }
        if let update = updateOverlayHostingView {
            update.frame = centerWorkspaceSlot.frame
        }
        if let bar = commandShortcutBarHostingView {
            bar.frame = centerWorkspaceSlot.frame
            if abs(commandShortcutBarState.availableWidth - centerWorkspaceSlot.frame.width) > 0.5 {
                commandShortcutBarState.availableWidth = centerWorkspaceSlot.frame.width
            }
        }
        if let bubble = floatingBubbleHostView {
            let margin: CGFloat = 12
            let maxWidth = max(220, min(500, centerFrame.width - margin * 2))
            let size = bubble.preferredSize(maxWidth: maxWidth)
            let bubbleX = max(centerFrame.minX + margin, centerFrame.maxX - size.width - margin)
            let bubbleY = max(centerFrame.minY + margin, centerFrame.maxY - size.height - margin)
            bubble.frame = CGRect(x: bubbleX, y: bubbleY, width: size.width, height: size.height)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color = NSColor.labelColor.withAlphaComponent(0.09).cgColor
            collapsedLeadingHairline.layer?.backgroundColor = color
            collapsedTrailingHairline.layer?.backgroundColor = color
        }
    }

    // MARK: - Helpers & Lazy Overlays

    private func layoutCenterSubtreeIfNeeded() {
        let cb = centerWorkspaceSlot.bounds
        guard cb.width > 0, cb.height > 0 else { return }

        if isToolDeckActive {
            if let hosting = centerHostingView, hosting.frame != cb {
                hosting.frame = cb
            }
            return
        }

        layoutPureCenterSubtreeIfNeeded()
    }

    private func layoutPureCenterSubtreeIfNeeded() {
        guard !isToolDeckActive else { return }
        let cb = centerWorkspaceSlot.bounds
        guard cb.width > 0, cb.height > 0 else { return }

        var splitTopY: CGFloat = 0
        if let banner = debugBannerHostingView {
            let bannerH = max(20, banner.fittingSize.height)
            banner.frame = CGRect(x: 0, y: 0, width: cb.width, height: bannerH)
            splitTopY = bannerH
        }
        let splitRect = CGRect(x: 0, y: splitTopY, width: cb.width, height: max(0, cb.height - splitTopY))
        pureSplitTreeView?.frame = splitRect
        restorationPlaceholderHostingView?.frame = splitRect
    }

    private func setLayoutResizing(_ active: Bool, source: String) {
        if active {
            activeResizeSources.insert(source)
        } else {
            activeResizeSources.remove(source)
        }
        let resizing = !activeResizeSources.isEmpty
        if centerState.isInteractiveResizing != resizing {
            centerState.isInteractiveResizing = resizing
            if !isToolDeckActive, let controller {
                syncPureCenterFastPath(controller: controller)
            }
        }
    }

    private func notifyRightSidebarContextChanged(
        surfaceOverride: Ghostty.SurfaceView? = nil,
        useSurfaceOverride: Bool = false,
        rootURLOverride: URL? = nil,
        useRootURLOverride: Bool = false,
        selectedModuleOverride: SidebarModule? = nil,
        isExpandedOverride: Bool? = nil
    ) {
        guard let controller, let window else { return }
        TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: window)?
            .syncRightSidebarState(
                controller: controller,
                window: window,
                hostView: self,
                surfaceOverride: surfaceOverride,
                useSurfaceOverride: useSurfaceOverride,
                rootURLOverride: rootURLOverride,
                useRootURLOverride: useRootURLOverride,
                selectedModuleOverride: selectedModuleOverride,
                isExpandedOverride: isExpandedOverride
            )
    }

    private func syncAdeckDaemonState(
        adeckDaemonEnabledOverride: Bool? = nil,
        presentedByScopeOverride: [String: String]? = nil
    ) {
        guard let controller, let window else { return }
        TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: window)?
            .syncAdeckDaemonSlot(
                controller: controller,
                window: window,
                hostView: self,
                adeckDaemonEnabledOverride: adeckDaemonEnabledOverride,
                presentedByScopeOverride: presentedByScopeOverride
            )
    }

    private func shouldDisplayVisualAgentCanvas(
        groupsOverride: [UUID: EmbeddedToolTabGroup]? = nil
    ) -> Bool {
        guard !isAdeckDaemonVisible, currentVisualAgentPresentation != nil else {
            return false
        }
        // Yield center visibility whenever an embedded file/diff/git tool tab is
        // actively focused in this window so links and diffs opened from visual mode
        // appear on top and return straight back to visual mode when closed.
        if let controller {
            let groups = groupsOverride ?? controller.embeddedToolDeck.groups
            if let focused = groups[controller.embeddedToolDeck.focusedGroupID],
               focused.activeTabID != nil {
                return false
            }
        }
        return true
    }

    private func updateVisualAgentSlotVisibility(
        groupsOverride: [UUID: EmbeddedToolTabGroup]? = nil
    ) {
        let showsVisual = shouldDisplayVisualAgentCanvas(groupsOverride: groupsOverride)
        visualAgentSlot.isHidden = !showsVisual
        centerWorkspaceSlot.isHidden = isAdeckDaemonVisible || showsVisual
        if showsVisual {
            BaseTerminalController.restoreWincRenderBuffers(in: visualAgentSlot)
        }
        if showsVisual,
           let window = self.window,
           window.firstResponder is Ghostty.SurfaceView {
            window.makeFirstResponder(window.contentView)
        }
        needsLayout = true
    }

    private func syncVisualAgentOverlay(_ presentation: TerminalVisualAgentPresentation?) {
        let wasActive = currentVisualAgentPresentation != nil
        currentVisualAgentPresentation = presentation

        guard let presentation, let controller else {
            dismissVisualAgentImmediately()
            if wasActive {
                updateVisualAgentSlotVisibility()
                self.controller?.syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)
                if !isAdeckDaemonVisible,
                   let surface = resolvedSidebarSurface,
                   let window = self.window,
                   window.isKeyWindow {
                    if window.firstResponder !== surface {
                        window.makeFirstResponder(surface)
                    }
                    self.controller?.syncFocusToSurfaceTree()
                }
            }
            return
        }

        if let state = visualAgentOverlayState, visualAgentHostingView != nil {
            state.presentation = presentation
            state.hasRevealedTerminalCanvas = controller.hasRevealedTerminalCanvas
            updateVisualAgentSlotVisibility()
            return
        }

        let state = TerminalVisualAgentOverlayState(
            presentation: presentation,
            hasRevealedTerminalCanvas: controller.hasRevealedTerminalCanvas
        )
        let rootView = TerminalVisualAgentRootView(
            state: state,
            controller: controller
        )
        let hosting = NSHostingView(rootView: rootView)
        hosting.sizingOptions = []
        hosting.setContentHuggingPriority(.defaultLow, for: .horizontal)
        hosting.setContentHuggingPriority(.defaultLow, for: .vertical)
        hosting.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hosting.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        hosting.frame = visualAgentSlot.bounds
        visualAgentSlot.addSubview(hosting)
        visualAgentHostingView = hosting
        visualAgentOverlayState = state
        updateVisualAgentSlotVisibility()
    }

    private func dismissVisualAgentImmediately() {
        visualAgentHostingView?.removeFromSuperview()
        visualAgentHostingView = nil
        visualAgentOverlayState = nil
        visualAgentSlot.isHidden = true
    }

    private func syncDrawerOverlay(_ presentation: AgentSessionDrawerPresentation?) {
        guard let presentation else {
            dismissDrawerImmediately()
            return
        }
        if currentDrawerID == presentation.id, drawerContainerView != nil {
            return
        }
        dismissDrawerImmediately()
        currentDrawerID = presentation.id

        let saved = UserDefaults.standard.object(forKey: "agentSessionDrawerWidth") as? Double ?? 680
        let state = TerminalDrawerOverlayState(width: CGFloat(saved), containerWidth: bounds.width)
        let container = NSView(frame: .zero)
        container.wantsLayer = true
        container.clipsToBounds = false
        container.layer?.masksToBounds = false
        let rootView = TerminalDrawerOverlayRootView(
            presentation: presentation,
            state: state,
            showsLeftSidebar: showsLeftRail,
            onDismiss: { [weak self] in
                guard let self, let controller = self.controller else { return }
                controller.agentSessionDrawer = nil
                if let surface = self.resolvedSidebarSurface,
                   let window = self.window,
                   window.firstResponder !== surface {
                    window.makeFirstResponder(surface)
                }
            }
        )
        let hosting = NSHostingView(rootView: rootView)
        hosting.wantsLayer = true
        hosting.clipsToBounds = false
        hosting.layer?.masksToBounds = false
        hosting.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: container.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        addSubview(container, positioned: .below, relativeTo: drawerDivider)
        container.isHidden = isAdeckDaemonVisible
        drawerDivider.isHidden = isAdeckDaemonVisible
        drawerContainerView = container
        drawerHostingView = hosting
        drawerOverlayState = state
        needsLayout = true
    }

    private func dismissDrawerImmediately() {
        currentDrawerID = nil
        liveDrawerWidth = nil
        drawerDivider.isHidden = true
        drawerHostingView?.removeFromSuperview()
        drawerHostingView = nil
        drawerOverlayState = nil
        drawerContainerView?.removeFromSuperview()
        drawerContainerView = nil
    }

    private func syncCommandPaletteOverlay(_ showing: Bool) {
        guard showing, let controller, let surfaceView = resolvedSidebarSurface else {
            commandPaletteHostingView?.removeFromSuperview()
            commandPaletteHostingView = nil
            return
        }
        if commandPaletteHostingView == nil {
            let hosting = NSHostingView(rootView: TerminalCommandPaletteOverlayRootView(
                controller: controller,
                surfaceView: surfaceView,
                ghostty: ghostty
            ))
            addSubview(hosting)
            commandPaletteHostingView = hosting
            needsLayout = true
        }
    }

    private func syncUpdateOverlay(_ visible: Bool) {
        guard visible else {
            updateOverlayHostingView?.removeFromSuperview()
            updateOverlayHostingView = nil
            return
        }
        if updateOverlayHostingView == nil {
            let hosting = NSHostingView(rootView: UpdateOverlay())
            addSubview(hosting)
            updateOverlayHostingView = hosting
            needsLayout = true
        }
    }

    private func syncFloatingBubbleOverlay(_ presentation: FloatingBubblePresentation?) {
        guard let presentation,
              let window = self.window,
              let controller = self.controller,
              presentation.targetWindowID == ObjectIdentifier(window),
              presentation.surfaceScope == .terminalOnly || presentation.surfaceScope == .workspace,
              !isAdeckDaemonVisible,
              !controller.isTerminalCoveredByToolTab,
              commandPaletteHostingView == nil,
              updateOverlayHostingView == nil,
              (drawerContainerView == nil || drawerContainerView?.isHidden == true),
              !commandShortcutBarState.isVisible else {
            floatingBubbleHostView?.removeFromSuperview()
            floatingBubbleHostView = nil
            return
        }

        let maxWidth = max(220, min(500, centerWorkspaceSlot.frame.width - 24))
        let bubbleView = FloatingBubbleCapsuleView(
            icon: presentation.icon,
            iconTint: presentation.iconTint,
            prefixText: presentation.prefixText,
            shortcutBadge: presentation.shortcutBadge,
            bodyText: presentation.bodyText,
            primaryHelp: presentation.primaryHelp,
            accessibilityLabel: presentation.accessibilityLabel,
            maxContentWidth: maxWidth,
            onTriggerEntry: { [weak controller] in
                FloatingBubbleCoordinator.shared.triggerPrimaryEntry(
                    for: presentation,
                    in: controller
                )
            },
            onDismiss: {
                FloatingBubbleCoordinator.shared.dismissActiveTemporarily()
            },
            onNeverShowAgain: {
                FloatingBubbleCoordinator.shared.neverShowActiveAgain()
            },
            onMuteAll: {
                FloatingBubbleCoordinator.shared.muteAllBubbles()
            },
            onHoverChanged: { hovering in
                FloatingBubbleCoordinator.shared.setHovering(hovering)
            }
        )

        if let existing = floatingBubbleHostView {
            existing.update(rootView: bubbleView)
        } else {
            let host = FloatingBubbleOverlayHostView(rootView: bubbleView)
            addSubview(host)
            floatingBubbleHostView = host
        }
        needsLayout = true
    }

    private func refreshFloatingBubbleSurfaceSignals(for surface: Ghostty.SurfaceView) {
        guard let controller = self.controller else { return }
        let agentID = Self.detectForegroundAgentID(for: surface)
        FloatingBubbleCoordinator.shared.noteForegroundAgentObserved(agentID, in: controller)

        let remoteHostNeedingHooks: String? = {
            guard case .remote(let endpoint) = surface.sshConnectionState else { return nil }
            let identifiers: [String?] = [endpoint.host, endpoint.groupLabel, surface.remoteHostName]
            if AdeckHUDManager.shared.hasEnhancedHooksInstalled(matchingIdentifiers: identifiers) {
                return nil
            }
            return surface.remoteHostName ?? endpoint.groupLabel
        }()
        FloatingBubbleCoordinator.shared.noteRemoteSSHStateObserved(
            hostNeedingHooks: remoteHostNeedingHooks,
            in: controller
        )
    }

    private static func detectForegroundAgentID(for surface: Ghostty.SurfaceView) -> String? {
        if let hudSession = AdeckHUDManager.shared.session(forSurfaceId: surface.id.uuidString) {
            return hudSession.session.source
        }
        if let path = surface.surfaceModel?.foregroundExecutablePath {
            let binary = (path as NSString).lastPathComponent.lowercased()
            for agent in ALAgentCatalog.all where agent.binaryNames.contains(where: { $0.lowercased() == binary }) {
                return agent.id
            }
        }
        return nil
    }

    private func scheduleCommandShortcutBarRefreshIfVisible() {
        guard CommandKeyMonitor.shared.isCommandHintBarVisible || commandShortcutBarState.isVisible else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.syncCommandShortcutBar()
        }
    }

    private func syncCommandShortcutBar(
        isHintBarVisibleOverride: Bool? = nil,
        activeKeyScopeOverride: CommandKeyMonitor.ActiveKeyScope? = nil
    ) {
        let activeInWindow = CommandKeyMonitor.shared.isHintBarActive(
            for: window,
            isHintBarVisibleOverride: isHintBarVisibleOverride,
            activeKeyScopeOverride: activeKeyScopeOverride
        )
        let blockedByModalOrDrawer = window?.attachedSheet != nil
            || commandPaletteHostingView != nil
            || updateOverlayHostingView != nil
            || (drawerContainerView != nil && drawerContainerView?.isHidden == false)

        guard activeInWindow, !blockedByModalOrDrawer, let controller else {
            if commandShortcutBarState.isVisible {
                commandShortcutBarState.isVisible = false
            }
            return
        }

        let context = buildCommandShortcutContext(for: controller)
        let items = MainWindowCommandShortcutBuilder.items(
            for: context,
            bindings: MainWindowCommandShortcutBindings.live(config: ghostty.config)
        )
        guard !items.isEmpty else {
            if commandShortcutBarState.isVisible {
                commandShortcutBarState.isVisible = false
            }
            return
        }

        if commandShortcutBarHostingView == nil {
            let hosting = CommandShortcutPassthroughHostingView(
                rootView: MainWindowCommandShortcutBarView(state: commandShortcutBarState)
            )
            hosting.sizingOptions = []
            hosting.frame = centerWorkspaceSlot.frame
            addSubview(hosting)
            commandShortcutBarHostingView = hosting
        }

        commandShortcutBarState.availableWidth = centerWorkspaceSlot.frame.width
        commandShortcutBarState.items = items
        if !commandShortcutBarState.isVisible {
            commandShortcutBarState.isVisible = true
        }
        needsLayout = true
    }

    private func buildCommandShortcutContext(
        for controller: TerminalController
    ) -> MainWindowCommandShortcutContext {
        let mode: MainWindowCommandShortcutContext.Mode
        if isAdeckDaemonVisible {
            mode = .adeckDaemonChat
        } else if shouldDisplayVisualAgentCanvas(), let presentation = currentVisualAgentPresentation {
            switch presentation {
            case .session:
                mode = .visualAgentSession(
                    canReturnToTerminal: VisualAgentClosePolicy.showsTerminalButton(for: presentation)
                )
            case .creating:
                mode = .visualAgentCreation
            case .streamingSession:
                mode = .visualAgentStreaming
            }
        } else if controller.embeddedToolDeck.isFocusedGroupShowingToolTab,
                  let activeTabID = controller.embeddedToolDeck.activeTabID,
                  let activeSession = controller.embeddedToolDeck.session(for: activeTabID) {
            let canSearch: Bool
            switch activeSession.kind {
            case .filePreview, .diffReview, .agentSessionDetail, .agentSessionHistory, .tokenUsage:
                canSearch = true
            case .gitLog, .gitConflictResolver:
                canSearch = false
            }
            mode = .embeddedToolTab(
                canSearch: canSearch,
                isDeckSplit: controller.embeddedToolDeck.isSplit
            )
        } else {
            mode = .terminal
        }

        let navigableTabCount: Int
        if controller.usesVerticalTabs {
            navigableTabCount = (controller.tabsModel?.canNavigateTabs(from: window) == true) ? 2 : 1
        } else {
            navigableTabCount = window?.tabGroup?.windows.count ?? 1
        }

        return MainWindowCommandShortcutContext(
            mode: mode,
            tabCount: navigableTabCount,
            splitCount: controller.surfaceTree.root?.leaves().count ?? 1,
            isSurfaceZoomed: controller.surfaceTree.zoomed != nil,
            hasOpenToolTabs: controller.embeddedToolDeck.hasOpenTabs,
            showsLeftRail: showsLeftRail,
            visualAgentToggleMode: controller.visualAgentTitlebarToggleMode
        )
    }
}

// MARK: - Flipped Slot & Drawer Overlay Helpers

private final class FlippedWorkspaceSlotView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class TerminalVisualAgentOverlayState: ObservableObject {
    @Published var presentation: TerminalVisualAgentPresentation
    @Published var hasRevealedTerminalCanvas: Bool

    init(
        presentation: TerminalVisualAgentPresentation,
        hasRevealedTerminalCanvas: Bool
    ) {
        self.presentation = presentation
        self.hasRevealedTerminalCanvas = hasRevealedTerminalCanvas
    }
}

private struct TerminalVisualAgentRootView: View {
    @ObservedObject var state: TerminalVisualAgentOverlayState
    weak var controller: TerminalController?

    var body: some View {
        switch state.presentation {
        case .creating(let draft):
            VisualAgentCreationView(
                initialDraft: draft,
                anchorWindow: controller?.window,
                onDirectoryChanged: { newPath in
                    guard let controller else { return }
                    VisualAgentSessionLauncher.updateCreationDirectory(newPath, in: controller)
                },
                onLaunch: { committedDraft, initialPrompt in
                    guard let controller else { return }
                    VisualAgentSessionLauncher.launchInCreationTab(
                        controller: controller,
                        draft: committedDraft,
                        initialPrompt: initialPrompt
                    )
                },
                onClose: {
                    controller?.handleVisualAgentHeaderClose()
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .session(let binding):
            let disposition = VisualAgentClosePolicy.headerCloseDisposition(
                for: .session(binding),
                hasRevealedTerminalCanvas: state.hasRevealedTerminalCanvas
            )
            let closeTooltip = disposition == .returnToTerminal
                ? ShortcutTooltipFormatter.tooltip(String(localized: "Return to Terminal"), shortcut: "Esc")
                : ShortcutTooltipFormatter.tooltip(
                    String(localized: "Close Tab"),
                    ghosttyAction: "close_surface",
                    fallback: "⌘W"
                )
            AgentSessionDetailView(
                record: binding.record,
                workingDirectory: binding.workingDirectory,
                initialSearchQuery: binding.initialSearchQuery,
                initialSearchOptions: binding.initialSearchOptions,
                initialScrollToTurnID: binding.initialScrollToTurnID,
                initialScrollToTurnToken: binding.initialScrollToTurnToken,
                isFullTabCanvas: true,
                allowsEscapeToClose: VisualAgentClosePolicy.allowsEscapeToReturnToTerminal(
                    for: .session(binding),
                    hasRevealedTerminalCanvas: state.hasRevealedTerminalCanvas
                ),
                closeButtonTooltip: closeTooltip,
                isBootstrapping: binding.isBootstrapping,
                pendingInitialPrompt: binding.pendingInitialPrompt,
                initialPromptSkippedToken: binding.initialPromptSkippedToken,
                onOpenTerminal: {
                    controller?.showTerminalCanvas()
                },
                onStartNewSession: {
                    guard let controller else { return }
                    let dir = binding.workingDirectory
                        ?? VisualAgentSessionLauncher.defaultWorkingDirectory(anchorWindow: controller.window)
                    let draft = VisualAgentCreationDraft(
                        workingDirectory: dir,
                        selectedAgentID: VisualAgentPreferences.preferredAgentID(explicit: binding.record.source.id)
                    )
                    controller.presentVisualAgentCreation(draft)
                },
                onLiveSessionRebound: { updatedRecord in
                    controller?.rebindVisualAgentSession(updatedRecord)
                },
                onClose: {
                    controller?.handleVisualAgentHeaderClose()
                }
            )
            .id(binding.record.boundLiveSurfaceID ?? binding.record.id)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .streamingSession(let binding):
            VisualAgentStreamingSessionView(
                binding: binding,
                onStartNewSession: {
                    guard let controller else { return }
                    let draft = VisualAgentCreationDraft(
                        workingDirectory: binding.workingDirectory,
                        selectedAgentID: VisualAgentPreferences.preferredAgentID(explicit: binding.agentID),
                        streamingOutputEnabled: VisualAgentPreferences.preferredStreamingOutputEnabled()
                    )
                    controller.presentVisualAgentCreation(draft)
                },
                onClose: {
                    controller?.handleVisualAgentHeaderClose()
                },
                onMetadataChange: { title, running in
                    guard let controller,
                          case .streamingSession(var current) = controller.visualAgentPresentation,
                          current.sessionID == binding.sessionID else {
                        return
                    }
                    var changed = false
                    if let title, current.title != title {
                        current.title = title
                        changed = true
                    }
                    if current.isRunning != running {
                        current.isRunning = running
                        changed = true
                    }
                    if changed {
                        controller.visualAgentPresentation = .streamingSession(current)
                    }
                }
            )
            .id(binding.sessionID)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

@MainActor
private final class TerminalDrawerOverlayState: ObservableObject {
    @Published var width: CGFloat
    @Published var containerWidth: CGFloat

    init(width: CGFloat, containerWidth: CGFloat) {
        self.width = width
        self.containerWidth = containerWidth
    }

    func update(width: CGFloat, containerWidth: CGFloat) {
        if abs(self.width - width) > 0.5 {
            self.width = width
        }
        if abs(self.containerWidth - containerWidth) > 0.5 {
            self.containerWidth = containerWidth
        }
    }
}

private struct TerminalDrawerOverlayRootView: View {
    let presentation: AgentSessionDrawerPresentation
    @ObservedObject var state: TerminalDrawerOverlayState
    let showsLeftSidebar: Bool
    let onDismiss: () -> Void

    var body: some View {
        AgentSessionDetailDrawerPanel(
            presentation: presentation,
            containerWidth: state.containerWidth,
            showsLeftSidebar: showsLeftSidebar,
            externalWidth: state.width,
            onDismiss: onDismiss
        )
    }
}

// MARK: - Center Canvas Thin Bridge (No Sidebars, No Rail, No Drawers)

@MainActor
final class TerminalCenterCanvasState: ObservableObject {
    @Published var lastFocusedSurface: Weak<Ghostty.SurfaceView>?
    @Published var isInteractiveResizing: Bool = false
}

struct TerminalCenterCanvasRootView: View {
    @ObservedObject var ghostty: Ghostty.App
    @ObservedObject var viewModel: TerminalController
    weak var delegate: (any TerminalViewDelegate)?
    @ObservedObject var state: TerminalCenterCanvasState
    let onResizeStateChange: (Bool, String) -> Void
    let onFocusedSurfaceChanged: (Ghostty.SurfaceView?) -> Void

    @FocusState private var focused: Bool
    @FocusedValue(\.ghosttySurfaceView) private var focusedSurface
    @FocusedValue(\.ghosttySurfacePwd) private var surfacePwd
    @FocusedValue(\.ghosttySurfaceCellSize) private var cellSize
    @State private var hasNotifiedInitialFocus = false

    private var sidebarSurface: Ghostty.SurfaceView? {
        state.lastFocusedSurface?.value ?? focusedSurface
    }

    private var sidebarRootURL: URL? {
        if let resolved = WorkspaceTargetResolver.localDirectoryURL(for: sidebarSurface) {
            return resolved
        }
        guard let rawPwd = surfacePwd, !rawPwd.isEmpty else { return nil }
        return URL(fileURLWithPath: rawPwd)
    }

    private var terminalTabContextTitle: String {
        if let folder = sidebarRootURL?.lastPathComponent, !folder.isEmpty, folder != "/" {
            return folder
        }
        let surfaceTitle = sidebarSurface?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !surfaceTitle.isEmpty {
            return surfaceTitle
        }
        return String(localized: "Terminal")
    }

    var body: some View {
        switch ghostty.readiness {
        case .loading:
            Text("Loading")
        case .error:
            ErrorView()
        case .ready:
            let toolDeck: EmbeddedToolTabDeck = viewModel.embeddedToolDeck
            EmbeddedToolTabSplitWorkspaceView(
                deck: toolDeck,
                terminalTitle: terminalTabContextTitle,
                terminalDirectory: sidebarRootURL,
                splitCount: viewModel.surfaceTree.root?.leaves().count ?? 1,
                hiddenTitlebarTopInset: ghostty.config.macosTitlebarStyle == .hidden ? 28 : 0,
                dividerColor: ghostty.config.splitDividerColor,
                themeBackgroundColor: state.lastFocusedSurface?.value?.backgroundColor
                    ?? ghostty.config.backgroundColor,
                themeForegroundColor: ghostty.config.foregroundColor
            ) {
                terminalCanvasColumn
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.ghosttyIsInteractiveResizing, state.isInteractiveResizing)
            .environment(\.ghosttyLayoutResizeStateChange, onResizeStateChange)
        }
    }

    @ViewBuilder
    private var terminalCanvasColumn: some View {
        VStack(spacing: 0) {
            if Ghostty.info.mode == GHOSTTY_BUILD_MODE_DEBUG || Ghostty.info.mode == GHOSTTY_BUILD_MODE_RELEASE_SAFE {
                DebugBuildWarningView()
            }

            ZStack {
                Color.clear
                TerminalSplitTreeView(
                    tree: viewModel.surfaceTree,
                    action: { delegate?.performSplitAction($0) },
                    paneVisualSessions: viewModel.paneVisualAgentSessions,
                    onPaneActivate: { surface in
                        guard viewModel.surfaceTree.contains(surface),
                              state.lastFocusedSurface?.value !== surface || viewModel.focusedSurface !== surface else {
                            return
                        }
                        state.lastFocusedSurface = Weak(surface)
                        delegate?.focusedSurfaceDidChange(to: surface)
                        onFocusedSurfaceChanged(surface)
                    },
                    onPaneReturnToTerminal: { surface in
                        viewModel.dismissPaneVisualAgentSession(forSurfaceID: surface.id, focusTerminal: true)
                    },
                    onPaneStartNewSession: { binding in
                        let dir = binding.workingDirectory
                            ?? VisualAgentSessionLauncher.defaultWorkingDirectory(anchorWindow: viewModel.window)
                        let draft = VisualAgentCreationDraft(
                            workingDirectory: dir,
                            selectedAgentID: VisualAgentPreferences.preferredAgentID(explicit: binding.record.source.id)
                        )
                        viewModel.presentVisualAgentCreation(draft)
                    }
                )
                .environmentObject(ghostty)
                .ghosttyLastFocusedSurface(state.lastFocusedSurface)
                .focused($focused)
                .onAppear {
                    self.focused = true
                    if state.lastFocusedSurface?.value == nil {
                        let seed: Ghostty.SurfaceView? = {
                            if let focusedSurface { return focusedSurface }
                            guard case .leaf(let view) = viewModel.surfaceTree.root else { return nil }
                            return view
                        }()
                        if let seed {
                            state.lastFocusedSurface = Weak(seed)
                            hasNotifiedInitialFocus = true
                            delegate?.focusedSurfaceDidChange(to: seed)
                            onFocusedSurfaceChanged(seed)
                        }
                    } else if !hasNotifiedInitialFocus, let seeded = state.lastFocusedSurface?.value {
                        hasNotifiedInitialFocus = true
                        delegate?.focusedSurfaceDidChange(to: seeded)
                        onFocusedSurfaceChanged(seeded)
                    }
                }
                .onChange(of: focusedSurface) { newValue in
                    if let newValue {
                        state.lastFocusedSurface = Weak(newValue)
                        delegate?.focusedSurfaceDidChange(to: newValue)
                        onFocusedSurfaceChanged(newValue)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .ghosttySurfaceDidBecomeFocused)) { note in
                    guard let surfaceView = note.object as? Ghostty.SurfaceView,
                          viewModel.surfaceTree.contains(surfaceView),
                          surfaceView !== state.lastFocusedSurface?.value else { return }
                    state.lastFocusedSurface = Weak(surfaceView)
                    delegate?.focusedSurfaceDidChange(to: surfaceView)
                    onFocusedSurfaceChanged(surfaceView)
                }
                .onChange(of: sidebarRootURL) { newValue in
                    delegate?.pwdDidChange(to: newValue)
                    onFocusedSurfaceChanged(sidebarSurface)
                }
                .onChange(of: cellSize) { newValue in
                    guard let size = newValue else { return }
                    delegate?.cellSizeDidChange(to: size)
                }
                .frame(
                    idealWidth: state.lastFocusedSurface?.value?.initialSize?.width,
                    idealHeight: state.lastFocusedSurface?.value?.initialSize?.height
                )

                if viewModel.terminalIsRestoring {
                    TerminalRestorationPlaceholder()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(ghostty.config.backgroundColor, ignoresSafeAreaEdges: [])
                        .onAppear { delegate?.restorationPlaceholderDidAppear() }
                        .onDisappear { delegate?.restorationPlaceholderDidDisappear() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct TerminalRestorationPlaceholderRootView: View {
    let backgroundColor: Color
    let onAppear: () -> Void
    let onDisappear: () -> Void

    var body: some View {
        TerminalRestorationPlaceholder()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(backgroundColor, ignoresSafeAreaEdges: [])
            .onAppear(perform: onAppear)
            .onDisappear(perform: onDisappear)
    }
}

private struct TerminalCommandPaletteOverlayRootView: View {
    @ObservedObject var controller: TerminalController
    let surfaceView: Ghostty.SurfaceView
    @ObservedObject var ghostty: Ghostty.App

    var body: some View {
        TerminalCommandPaletteView(
            surfaceView: surfaceView,
            isPresented: $controller.commandPaletteIsShowing,
            ghosttyConfig: ghostty.config,
            updateViewModel: (NSApp.delegate as? AppDelegate)?.updateViewModel
        ) { action in
            controller.performAction(action, on: surfaceView)
        }
    }
}
#endif
