import SwiftUI
import Combine
import AppKit
import GhosttyKit
import AdeckHUD
import AdeckCore
import Darwin
import SystemConfiguration

/// Observes a window's native tab group and publishes an ordered list of tabs
/// for the Chrome-style vertical rail.
///
/// Each model is owned by a single `TerminalController` (there is one window
/// per tab). Because the underlying `NSWindowTabGroup` is shared across all
/// tabs in a group, every window renders an identical rail, so switching tabs
/// is seamless.
@MainActor
final class WindowTabsModel: ObservableObject {
    /// A single tab row in the rail.
    struct Tab: Identifiable, Equatable {
        struct SurfaceTitle: Identifiable, Equatable {
            let id: UUID
            let title: String
            let isFocused: Bool
            var agentSessionTitle: String?
            var agentExecutionStatus: AgentTabExecutionStatus?
            /// Canonical Agent brand source (e.g. `"claude"`, `"codex"`, `"antigravity"`),
            /// or `nil` when this pane is a plain shell / terminal.
            var agentSource: String?
            /// True when this pane is currently rendered in Visual Agent mode rather than
            /// a live terminal canvas.
            var isVisualAgent: Bool = false
            /// True when any hook-tracked agent session in this tab finished a turn
            /// while the tab was unfocused and has not yet been viewed.
            var hasUnseenAgentCompletion: Bool = false
        }

        let id: ObjectIdentifier
        let title: String
        let surfaceTitles: [SurfaceTitle]
        let isSelected: Bool
        let hasBell: Bool
        let hasAgentAttention: Bool
        let tabColor: TerminalTabColor
        let window: NSWindow

        enum ResidencyState: Equatable, Sendable {
            /// Live terminal surfaces are active in memory.
            case live
            /// Restored from session persistence; surfaces have not been materialized yet.
            case restoredDeferred
            /// Idle background Agent tab whose PTY processes were reclaimed to save memory.
            case hibernated

            var leadingSymbolName: String? {
                switch self {
                case .live: nil
                case .restoredDeferred: "clock.arrow.circlepath"
                case .hibernated: "moon.zzz.fill"
                }
            }

            var compactSymbolName: String {
                switch self {
                case .live: "terminal"
                case .restoredDeferred: "clock.arrow.circlepath"
                case .hibernated: "moon.zzz.fill"
                }
            }

            var badgeTitle: String? {
                switch self {
                case .live, .restoredDeferred: nil
                case .hibernated: String(localized: "Sleeping")
                }
            }

            var accessibilityStatusLabel: String? {
                switch self {
                case .live: nil
                case .restoredDeferred: String(localized: "Pending restore, not loaded yet")
                case .hibernated: String(localized: "Idle Agent sleeping, resources reclaimed")
                }
            }
        }

        /// The focused surface's working directory, including saved metadata
        /// for tabs whose terminal surfaces have not been materialized yet.
        let pwd: String?
        var hasDeferredSurfaces = false
        var isHibernated = false
        var sshConnectionState: SSHConnectionState = .unknown
        /// Remote directory parsed from visible shell prompts when the remote
        /// host does not emit OSC 0/2 `user@host:path` window titles.
        var remotePromptDirectory: String?
        /// Presentation-only title from the live foreground agent session (e.g.
        /// `/rename` or provider thread summary), shown in the rail when the
        /// user has not manually overridden the tab title.
        var agentSessionTitle: String?
        /// Live execution state of the foreground agent session(s) in this tab,
        /// used to render compact Codex-like status glyphs when the CLI itself
        /// does not emit native OSC title indicators (e.g. Antigravity `agy`).
        var agentExecutionStatus: AgentTabExecutionStatus?
        /// True when any hook-tracked agent session in this tab finished a turn
        /// while the tab was unfocused and has not yet been viewed.
        var hasUnseenAgentCompletion: Bool = false
        /// Canonical Agent brand source for this tab's focused/primary pane
        /// (e.g. `"claude"`, `"codex"`, `"antigravity"`), or `nil` for a terminal tab.
        var agentSource: String? = nil
        /// True when the tab (or its focused split pane) is currently rendered in
        /// Visual Agent mode (`visualAgentPresentation` / `paneVisualAgentSessions`),
        /// false when running directly inside a native terminal canvas.
        var isVisualAgent: Bool = false

        var residencyState: ResidencyState {
            if isHibernated { return .hibernated }
            if hasDeferredSurfaces { return .restoredDeferred }
            return .live
        }

        var isReclaimed: Bool { residencyState != .live }

        var titleOpacity: Double { isReclaimed ? 0.8 : 1 }
    }

    @Published private(set) var tabs: [Tab] = []

    /// True while this rail's owning window is actually visible on screen (active
    /// tab in its tab group and not miniaturized). Hidden background tabs pause
    /// KVO/Combine observations and SwiftUI rail rebuilds until re-selected.
    @Published private(set) var isWindowVisible: Bool = true

    /// The window this model is anchored to. Used to resolve the tab group.
    private weak var window: NSWindow?

    /// Exposes the owning window so sibling sidebar sections can scope state to
    /// this window's native `NSWindowTabGroup`.
    var anchorWindow: NSWindow? { window }

    /// Shared per-tab-group backing store owning KVO/Combine observers and tab snapshots.
    private(set) weak var sharedStore: TabGroupTabsStore?

    /// Subscription forwarding `sharedStore.$tabs` into `self.tabs` only while visible.
    private var storeCancellable: AnyCancellable?
    private var isClosed = false

    init(window: NSWindow) {
        self.window = window
        self.isWindowVisible = Self.computeWindowVisible(window)

        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(handleWindowVisibilityChange),
            name: NSWindow.didChangeOcclusionStateNotification, object: window)
        center.addObserver(
            self, selector: #selector(handleWindowVisibilityChange),
            name: NSWindow.didMiniaturizeNotification, object: window)
        center.addObserver(
            self, selector: #selector(handleWindowVisibilityChange),
            name: NSWindow.didDeminiaturizeNotification, object: window)

        let store = TabGroupTabsStoreRegistry.shared.store(
            for: window,
            materializeTabGroup: isWindowVisible
        )
        self.sharedStore = store

        if isWindowVisible {
            syncFromStore(store)
            subscribeToStore(store)
        }
    }

    private static func computeWindowVisible(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window.occlusionState.contains(.visible) && !window.isMiniaturized
    }

    deinit {
        storeCancellable?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    /// Updates the anchor window reference when a shared tab-group rail is
    /// reparented onto another tab in the same native `NSWindowTabGroup`.
    func retargetAnchorWindow(_ newWindow: NSWindow) {
        guard window !== newWindow else { return }
        if let oldWindow = window {
            NotificationCenter.default.removeObserver(
                self, name: NSWindow.didChangeOcclusionStateNotification, object: oldWindow)
            NotificationCenter.default.removeObserver(
                self, name: NSWindow.didMiniaturizeNotification, object: oldWindow)
            NotificationCenter.default.removeObserver(
                self, name: NSWindow.didDeminiaturizeNotification, object: oldWindow)
        }
        window = newWindow
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(handleWindowVisibilityChange),
            name: NSWindow.didChangeOcclusionStateNotification, object: newWindow)
        center.addObserver(
            self, selector: #selector(handleWindowVisibilityChange),
            name: NSWindow.didMiniaturizeNotification, object: newWindow)
        center.addObserver(
            self, selector: #selector(handleWindowVisibilityChange),
            name: NSWindow.didDeminiaturizeNotification, object: newWindow)
        isWindowVisible = Self.computeWindowVisible(newWindow)
        if let store = resolveStore(materializeTabGroup: true) {
            store.noteWindowVisibilityChanged()
            syncFromStore(store)
            subscribeToStore(store)
        }
    }

    /// Detaches this model's observers without unregistering its anchor window
    /// from `TabGroupTabsStoreRegistry`. Used by shared chrome coordinators
    /// when merging or tearing down a view-layer rail model while the window
    /// itself remains alive.
    func detachObservers() {
        isClosed = true
        storeCancellable?.cancel()
        storeCancellable = nil
        NotificationCenter.default.removeObserver(self)
        if let window {
            TabHoverDetailController.shared.endHover(for: ObjectIdentifier(window))
        }
        sharedStore = nil
        isWindowVisible = false
        tabs = []
        window = nil
    }

    /// Stop observing and release cached tab windows when the owning terminal
    /// window is closing. `Tab` intentionally holds `NSWindow` strongly while
    /// the rail is live so rows can activate tabs; after close that would form
    /// a retention cycle through `window.windowController`.
    func prepareForWindowClose() {
        let closingWindow = window
        detachObservers()
        if let closingWindow {
            TabGroupTabsStoreRegistry.shared.unregister(window: closingWindow)
        }
    }

    @discardableResult
    private func resolveStore(materializeTabGroup: Bool = true) -> TabGroupTabsStore? {
        guard !isClosed, let window else { return nil }
        let store = TabGroupTabsStoreRegistry.shared.store(
            for: window,
            materializeTabGroup: materializeTabGroup
        )
        if sharedStore !== store {
            sharedStore = store
            if isWindowVisible || storeCancellable != nil {
                subscribeToStore(store)
            }
        }
        return store
    }

    private func subscribeToStore(_ store: TabGroupTabsStore) {
        storeCancellable?.cancel()
        storeCancellable = store.$tabs
            .dropFirst()
            .sink { [weak self] updated in
                guard let self, !self.isClosed else { return }
                if self.tabs != updated {
                    self.tabs = updated
                }
            }
    }

    private func syncFromStore(_ store: TabGroupTabsStore) {
        if tabs != store.tabs {
            tabs = store.tabs
        }
    }

    @objc nonisolated private func handleWindowVisibilityChange() {
        Task { @MainActor [weak self] in
            self?.updateWindowVisibility()
        }
    }

    private func updateWindowVisibility() {
        guard !isClosed else { return }
        let visible = Self.computeWindowVisible(window)
        guard visible != isWindowVisible else { return }
        isWindowVisible = visible
        if visible {
            if let store = resolveStore(materializeTabGroup: true) {
                store.noteWindowVisibilityChanged()
                syncFromStore(store)
                subscribeToStore(store)
            }
        } else {
            // Stop pushing store snapshots into hidden background SwiftUI rails,
            // while keeping the shared TabGroupTabsStore observers warm.
            storeCancellable?.cancel()
            storeCancellable = nil
            sharedStore?.noteWindowVisibilityChanged()
        }
    }

    static func agentPresentation(
        for surface: Ghostty.SurfaceView
    ) -> (title: String?, executionStatus: AgentTabExecutionStatus?, source: String?) {
        guard !surface.processExited else {
            TabRailAgentResolver.invalidateCache(forSurfaceID: surface.id)
            return (nil, nil, nil)
        }
        let context = AdeckHUDManager.shared.currentAgentTitleContext(
            forSurfaceId: surface.id.uuidString,
            foregroundProcess: {
                (
                    pid: surface.surfaceModel?.foregroundPID,
                    executablePath: surface.surfaceModel?.foregroundExecutablePath
                )
            }
        )
        let candidate = context?.renamedTitle ?? context?.sessionTitle
        let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed?.isEmpty == false ? trimmed : nil
        let resolvedSource = TabRailAgentResolver.resolveAgentSource(
            for: surface,
            hookSource: context?.source
        )
        return (title, AgentTabExecutionStatus(agentStatus: context?.status), resolvedSource)
    }

    static func combinedExecutionStatus(
        _ statuses: [AgentTabExecutionStatus?]
    ) -> AgentTabExecutionStatus? {
        if statuses.contains(.waiting) { return .waiting }
        if statuses.contains(.working) { return .working }
        return nil
    }

    static func resolveRemotePromptDirectory(
        titleCandidates: [String],
        surface: Ghostty.SurfaceView?,
        sshState: SSHConnectionState,
        isSelected: Bool,
        localHostnames: Set<String>
    ) -> String? {
        guard case .remote(let endpoint) = sshState else {
            surface?.clearRemotePromptDirectory()
            return nil
        }
        if let remotePwd = surface?.remotePwd, !remotePwd.isEmpty {
            surface?.recordRemotePromptDirectory(remotePwd, for: endpoint)
            return remotePwd
        }
        if let titlePath = VerticalTabRail.remoteTitlePath(
            from: titleCandidates,
            sshState: sshState,
            localHostnames: localHostnames) {
            surface?.recordRemotePromptDirectory(titlePath, for: endpoint)
            return titlePath
        }
        return surface?.remotePromptDirectory(
            for: endpoint,
            localHostnames: localHostnames,
            ttl: isSelected ? 0.45 : 1.5)
    }

    /// Request a coalesced rebuild on the shared tab-group store.
    func scheduleRebuild() {
        resolveStore(materializeTabGroup: true)?.scheduleRebuild()
    }

    /// All windows in our tab group, in tab order. Falls back to just our own
    /// window when there's no real group (a lone window shows a single row).
    private var orderedWindows: [NSWindow] {
        resolveStore(materializeTabGroup: true)?.orderedWindows ?? []
    }

    /// Kept as a small pure predicate so the close-race regression is testable
    /// without constructing a live Ghostty surface.
    nonisolated static func shouldIncludeTab(
        hasContentView: Bool,
        hasPersistableSession: Bool
    ) -> Bool {
        hasContentView && hasPersistableSession
    }

    func rebuild(assumingSelected selectedOverride: NSWindow? = nil) {
        guard let store = resolveStore(materializeTabGroup: true) else {
            tabs = []
            return
        }
        store.rebuild(assumingSelected: selectedOverride)
        syncFromStore(store)
    }

    /// Synchronizes selection on the shared tab-group store right before presenting
    /// this tab window. When the tab list topology is unchanged, this performs an
    /// O(1) selection-only update with zero observer churn or metadata re-scans.
    @discardableResult
    func prepareForPresentation(selectedWindow: NSWindow? = nil) -> Bool {
        guard let target = selectedWindow ?? window,
              let store = resolveStore(materializeTabGroup: true) else {
            return false
        }
        store.noteWindowVisibilityChanged()
        store.prepareSelection(targetWindow: target)
        let didChange = tabs != store.tabs
        if didChange {
            tabs = store.tabs
        }
        if storeCancellable == nil {
            subscribeToStore(store)
        }
        return didChange
    }

    // MARK: Derived state

    /// Number of tabs currently in the group.
    var tabCount: Int { tabs.count }

    /// Number of idle Agent tabs in this group currently sleeping with reclaimed resources.
    var hibernatedTabCount: Int {
        tabs.count { $0.residencyState == .hibernated }
    }

    /// The index of the given tab in the current ordering, if present.
    func index(of tab: Tab) -> Int? {
        tabs.firstIndex { $0.id == tab.id }
    }

    static func visualOrder(
        for tabs: [Tab],
        autoGroup: Bool,
        excludingCollapsedGroupIDs collapsedGroupIDs: Set<String> = []
    ) -> [Tab] {
        autoGroup
            ? VerticalTabRail.groupedVisualOrder(
                for: tabs,
                excludingCollapsedGroupIDs: collapsedGroupIDs
            )
            : tabs
    }

    static func shortcutIndex(
        for tab: Tab,
        in tabs: [Tab],
        autoGroup: Bool,
        excludingCollapsedGroupIDs collapsedGroupIDs: Set<String> = []
    ) -> Int? {
        guard let index = visualOrder(
            for: tabs,
            autoGroup: autoGroup,
            excludingCollapsedGroupIDs: collapsedGroupIDs
        ).firstIndex(where: { $0.id == tab.id }),
              index < 9 else { return nil }
        return index + 1
    }

    func shortcutHint(
        for tab: Tab,
        autoGroup: Bool,
        excludingCollapsedGroupIDs collapsedGroupIDs: Set<String> = []
    ) -> String? {
        shortcutHint(
            for: tab,
            in: tabs,
            autoGroup: autoGroup,
            excludingCollapsedGroupIDs: collapsedGroupIDs
        )
    }

    func shortcutHint(
        for tab: Tab,
        in tabSnapshot: [Tab],
        autoGroup: Bool,
        excludingCollapsedGroupIDs collapsedGroupIDs: Set<String> = []
    ) -> String? {
        let orderedTabs = Self.visualOrder(
            for: tabSnapshot,
            autoGroup: autoGroup,
            excludingCollapsedGroupIDs: collapsedGroupIDs
        )
        return shortcutHint(for: tab, inOrderedTabs: orderedTabs)
    }

    func shortcutHint(for tab: Tab, inOrderedTabs orderedTabs: [Tab]) -> String? {
        guard let index = orderedTabs.firstIndex(where: { $0.id == tab.id }),
              let controller = window?.windowController as? TerminalController else { return nil }
        if index < 9,
           let shortcut = controller.ghostty.config.keyboardShortcut(for: "goto_tab:\(index + 1)") {
            return "\(shortcut)"
        }
        if index == orderedTabs.count - 1,
           let shortcut = controller.ghostty.config.keyboardShortcut(for: "last_tab") {
            return "\(shortcut)"
        }
        return nil
    }

    private func freshCanonicalTabsForNavigation() -> [Tab] {
        if let store = resolveStore(materializeTabGroup: true) {
            store.ensureFreshTabsForNavigation()
            syncFromStore(store)
            return store.tabs
        }
        return tabs
    }

    func visualOrderedWindows(
        excludingCollapsedGroupIDs collapsedGroupIDs: Set<String> = []
    ) -> [NSWindow]? {
        let canonicalTabs = freshCanonicalTabsForNavigation()
        let windows = Self.visualOrder(
            for: canonicalTabs,
            autoGroup: verticalTabRailAutoGroupEnabled(),
            excludingCollapsedGroupIDs: collapsedGroupIDs
        ).map(\.window)
        return windows.isEmpty ? nil : windows
    }

    /// Returns both the full visual window order and the navigable (non-collapsed)
    /// visual window order from one canonical snapshot so tab switching and
    /// `⌘1…⌘9` ignore tabs hidden inside collapsed directory/sub-project groups.
    func navigationWindowOrders(
        sidebarExpanded: Bool? = nil,
        collapsedGroupIDs: Set<String>? = nil
    ) -> (visual: [NSWindow], navigable: [NSWindow])? {
        let canonicalTabs = freshCanonicalTabsForNavigation()
        let autoGroup = verticalTabRailAutoGroupEnabled()
        let visualTabs = Self.visualOrder(for: canonicalTabs, autoGroup: autoGroup)
        guard !visualTabs.isEmpty else { return nil }
        let isSidebarExpanded = sidebarExpanded ?? LeftSidebarVisibility.shared.isExpanded
        let resolvedCollapsed = collapsedGroupIDs ?? TabGroupCollapseStore.shared.collapsedGroupIDs
        let effectiveCollapsed: Set<String> = (autoGroup && isSidebarExpanded) ? resolvedCollapsed : []
        let navigableTabs = effectiveCollapsed.isEmpty
            ? visualTabs
            : Self.visualOrder(
                for: canonicalTabs,
                autoGroup: autoGroup,
                excludingCollapsedGroupIDs: effectiveCollapsed
            )
        return (visual: visualTabs.map(\.window), navigable: navigableTabs.map(\.window))
    }

    /// Whether previous/next tab cycling from `selectedWindow` can switch to
    /// another non-collapsed tab in the rail.
    func canNavigateTabs(
        from selectedWindow: NSWindow? = nil,
        sidebarExpanded: Bool? = nil,
        collapsedGroupIDs: Set<String>? = nil
    ) -> Bool {
        guard let orders = navigationWindowOrders(
            sidebarExpanded: sidebarExpanded,
            collapsedGroupIDs: collapsedGroupIDs
        ) else {
            return false
        }
        guard let active = selectedWindow ?? window?.tabGroup?.selectedWindow ?? window else {
            return orders.navigable.count > 1
        }
        return TerminalTabNavigation.canCycleTabs(
            selected: active,
            navigableOrder: orders.navigable,
            isSame: { $0 === $1 }
        )
    }

    // MARK: Actions

    func select(_ tab: Tab) {
        TabHoverDetailController.shared.dismiss()
        // A click can arrive from a row rendered immediately before its window
        // started closing. Never allow that stale model value to reopen the
        // content-less NSWindow.
        guard orderedWindows.contains(where: { $0 === tab.window }) else {
            rebuild()
            return
        }
        TabSwitchProfiler.shared.beginSwitch(
            source: .railClick,
            targetWindowID: ObjectIdentifier(tab.window)
        )
        if let previous = window?.tabGroup?.selectedWindow, previous !== tab.window {
            (previous.windowController as? TerminalController)?.cancelPendingRestoration()
        }
        let targetController = tab.window.windowController as? TerminalController
        let wasAlreadyKey = tab.window.isKeyWindow
        // Wrap shared-chrome reparenting, layout, and window ordering in a
        // non-animated CATransaction so Core Animation never commits an
        // intermediate frame where the outgoing tab lost its left rail or
        // titlebar controls before the destination tab appears.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Sync selection on the shared store in O(1) and reparent the single shared
        // left/right chrome views into the destination window before ordering front.
        if let targetController {
            targetController.acknowledgeVisibleTabAlertsForViewing(assumingActiveApp: true)
            _ = targetController.tabsModel?.prepareForPresentation(selectedWindow: tab.window)
            TabGroupChromeCoordinatorRegistry.shared.activate(controller: targetController, in: tab.window)
            targetController.markPendingExplicitTabSwitchFocus()
            tab.window.layoutIfNeeded()
        }
        // Let AppKit select and present its tab in one operation. Mutating selectedWindow
        // separately can order out the current group before its replacement is ready.
        tab.window.makeKeyAndOrderFront(nil)
        // If AppKit kept another tab selected in the group, immediately restore
        // shared chrome back onto that still-visible window so its left rail
        // and titlebar buttons never remain detached.
        if let group = tab.window.tabGroup,
           let stillSelected = group.selectedWindow,
           stillSelected !== tab.window,
           let stillController = stillSelected.windowController as? TerminalController {
            TabGroupChromeCoordinatorRegistry.shared.activate(controller: stillController, in: stillSelected)
            stillSelected.layoutIfNeeded()
        }
        CATransaction.commit()
        // Always transfer keyboard focus to the visible center terminal on explicit
        // tab selection (and re-assert on the next runloop turn after AppKit settles).
        targetController?.focusTerminalForTabSwitch(in: tab.window)
        // When switching from a different tab while the app is active,
        // `makeKeyAndOrderFront` typically triggers `windowDidBecomeKey` ->
        // `syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)`.
        // However, if the window was already key (e.g. leaving a AdeckDaemon
        // overlay) or did not immediately become key (e.g. clicking the rail
        // while inactive or while another panel retains key status), force the
        // occlusion/redraw sync here so a purged background surface never
        // remains blank.
        if wasAlreadyKey || !tab.window.isKeyWindow {
            (tab.window.windowController as? BaseTerminalController)?
                .syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)
            // Already-key or non-key tabs may not emit a new key notification.
            // This only shows the placeholder; its appearance starts
            // asynchronous content preparation.
            (tab.window.windowController as? TerminalController)?.activatePendingRestorationIfNeeded()
        }
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        TabSwitchProfiler.shared.finishIfMatching(windowID: ObjectIdentifier(tab.window))
    }

    func close(_ tab: Tab) {
        tab.window.performClose(nil)
    }

    func wakeHibernatedTabsInGroup() {
        for tab in tabs where tab.residencyState == .hibernated {
            (tab.window.windowController as? TerminalController)?.wakeHibernatedTab()
        }
        AgentHibernationController.shared.refreshHibernatedCount()
        rebuild()
    }

    func newTab() {
        guard let window,
              let appDelegate = NSApp.delegate as? AppDelegate else { return }
        _ = TerminalController.newTab(appDelegate.ghostty, from: window)
    }

    /// Creates a new terminal tab scoped to a project group's working directory
    /// when available, falling back to a default new tab otherwise.
    func newTab(in group: TabGroup) {
        guard let window,
              let appDelegate = NSApp.delegate as? AppDelegate else { return }
        var config: Ghostty.SurfaceConfiguration?
        if let localPath = group.gitPath, !localPath.isEmpty {
            var surfaceConfig = Ghostty.SurfaceConfiguration()
            surfaceConfig.workingDirectory = localPath
            config = surfaceConfig
        } else if let representativePwd = group.allTabs.first(where: { !($0.pwd?.isEmpty ?? true) })?.pwd {
            var surfaceConfig = Ghostty.SurfaceConfiguration()
            surfaceConfig.workingDirectory = representativePwd
            config = surfaceConfig
        }
        _ = TerminalController.newTab(appDelegate.ghostty, from: window, withBaseConfig: config)
    }

    /// Move an existing split surface into a new native tab in this tab group.
    /// This powers dropping a terminal pane onto the vertical tab label rail.
    func newTab(from surface: Ghostty.SurfaceView) {
        guard let window,
              let parentController = window.windowController as? TerminalController,
              let appDelegate = NSApp.delegate as? AppDelegate else { return }

        // Match normal tab creation behavior: don't remove the pane first if the
        // destination cannot accept a new tab while in non-native fullscreen.
        if let fullscreenStyle = parentController.fullscreenStyle,
           fullscreenStyle.isFullscreen && !fullscreenStyle.supportsTabs {
            _ = TerminalController.newTab(appDelegate.ghostty, from: window)
            return
        }

        let sourceController = NSApp.windows.compactMap { $0.windowController as? BaseTerminalController }
            .first { $0.surfaceTree.root?.node(view: surface) != nil }
        let selectedModule = sourceController?.rightSidebarSelectedModule
        guard let tree = sourceController?.detachSurfaceForNewTab(surface) else { return }

        _ = TerminalController.newTab(
            appDelegate.ghostty,
            from: window,
            withSurfaceTree: tree,
            sidebarSelectedModule: selectedModule)
    }

    /// Reorder the tab identified by `id` to `newIndex` within the native tab
    /// group. This mirrors the logic used by the `move_tab` keybinding action:
    /// remove the window from the group, then re-insert it adjacent to the
    /// window currently occupying the destination slot.
    ///
    /// `.below` inserts before (to the left/above of) the anchor and `.above`
    /// inserts after it, matching how the rest of the app moves tabs.
    func moveTab(id: Tab.ID, toIndex newIndex: Int) {
        guard let window, let group = window.tabGroup else { return }
        let windows = group.windows
        guard windows.count > 1 else { return }
        guard let oldIndex = windows.firstIndex(
            where: { ObjectIdentifier($0) == id }) else { return }

        let clamped = max(0, min(newIndex, windows.count - 1))
        guard clamped != oldIndex else { return }

        let moved = windows[oldIndex]
        // Capture the anchor window reference before mutating the group so the
        // index shift from removal doesn't matter.
        let anchor = windows[clamped]
        let selected = group.selectedWindow

        // Suppress animations for an instant reorder; the rail drives its own
        // visual feedback during the drag.
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        group.removeWindow(moved)
        anchor.addTabbedWindowSafely(moved, ordered: clamped < oldIndex ? .below : .above)
        // Preserve the previously selected tab; reordering shouldn't change it.
        if let selected {
            group.selectedWindow = selected
        }
        NSAnimationContext.endGrouping()

        (window.windowController as? TerminalController)?.relabelTabs()
        rebuild()
    }

    /// Reorder the native tab group so its windows match `orderedIDs` exactly.
    /// The grouped rail computes the desired flattened window order from its
    /// drag-reordered working copy and hands it here; we apply it by moving the
    /// window that belongs at each slot into place (a selection-sort over the
    /// native group), mirroring how `moveTab` re-tabs windows.
    ///
    /// `.below` inserts before (to the left/above of) the anchor.
    func applyOrder(_ orderedIDs: [Tab.ID]) {
        guard let window, let group = window.tabGroup else { return }
        guard group.windows.count > 1 else { return }
        let selected = group.selectedWindow

        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        for i in 0..<orderedIDs.count {
            let current = group.windows
            guard i < current.count else { break }
            // Slot already correct.
            if ObjectIdentifier(current[i]) == orderedIDs[i] { continue }
            // The window that belongs at `i` currently sits to the right (slots
            // < i are already finalized). Move it just before the slot's anchor.
            guard let from = current.firstIndex(
                where: { ObjectIdentifier($0) == orderedIDs[i] }),
                from > i else { continue }
            let moved = current[from]
            let anchor = current[i]
            group.removeWindow(moved)
            anchor.addTabbedWindowSafely(moved, ordered: .below)
        }
        if let selected {
            group.selectedWindow = selected
        }
        NSAnimationContext.endGrouping()

        (window.windowController as? TerminalController)?.relabelTabs()
        rebuild()
    }
}

/// UserDefaults key backing the rail's "group tabs by directory" preference.
/// Shared between the `@AppStorage` in the rail and the context-menu toggle.
let verticalTabRailAutoGroupKey = "VerticalTabRailAutoGroup"

private enum TabRailStyle {
    static var accent: Color { AdeckHighlight.accent }
    static let surface = Color(nsColor: .underPageBackgroundColor)
    static let raised = Color.primary.opacity(0.045)
    static let hairline = Color.primary.opacity(0.085)
}

/// Whether directory auto-grouping is currently enabled. Defaults to `true`
/// (the feature is on by default) when the user hasn't set a preference yet.
@MainActor
func verticalTabRailAutoGroupEnabled() -> Bool {
    UserDefaults.standard.object(forKey: verticalTabRailAutoGroupKey) as? Bool ?? true
}

@MainActor
final class LeftSidebarVisibility: ObservableObject {
    static let shared = LeftSidebarVisibility()

    @Published private(set) var isExpanded = true

    private init() {}

    func toggle() {
        isExpanded.toggle()
    }

    func expand() {
        isExpanded = true
    }
}

enum TabRailCompactMetrics {
    static let tileSize: CGFloat = 32
    static let tileCornerRadius: CGFloat = 9
    static let iconFontSize: CGFloat = 12.5
    static let selectedFillOpacity: Double = 0.24
    static let unselectedFillOpacity: Double = 0.055
    static let hoveredUnselectedFillOpacity: Double = 0.095
    static let selectedBorderOpacity: Double = 0.48
    static let statusDotSize: CGFloat = 6
    static let statusDotPadding: CGFloat = 4
    static let tileSpacing: CGFloat = 4
    static let horizontalPadding: CGFloat = 6
    static let verticalPadding: CGFloat = 8
    static let newTabIconSize: CGFloat = 12
    static let newTabVerticalPadding: CGFloat = 6
    static let transitionDuration: Double = 0.16

    static func statusNSColor(
        hasAgentAttention: Bool,
        agentExecutionStatus: AgentTabExecutionStatus?,
        hasBell: Bool,
        hasUnseenAgentCompletion: Bool = false,
        tabDisplayColor: NSColor? = nil
    ) -> NSColor? {
        if hasAgentAttention { return TabRailAdaptiveColor.attentionRedNSColor }
        if agentExecutionStatus == .waiting { return TabRailAdaptiveColor.waitingOrangeNSColor }
        if hasUnseenAgentCompletion { return TabRailAdaptiveColor.runningGreenNSColor }
        if hasBell { return TabRailAdaptiveColor.bellNSColor }
        if agentExecutionStatus == .working { return TabRailAdaptiveColor.runningGreenNSColor }
        if let tabDisplayColor { return tabDisplayColor }
        return nil
    }

    static func statusColor(
        hasAgentAttention: Bool,
        agentExecutionStatus: AgentTabExecutionStatus?,
        hasBell: Bool,
        hasUnseenAgentCompletion: Bool = false,
        tabDisplayColor: NSColor? = nil
    ) -> Color? {
        statusNSColor(
            hasAgentAttention: hasAgentAttention,
            agentExecutionStatus: agentExecutionStatus,
            hasBell: hasBell,
            hasUnseenAgentCompletion: hasUnseenAgentCompletion,
            tabDisplayColor: tabDisplayColor
        ).map(Color.init(nsColor:))
    }
}

enum VerticalTabRailLayout {
    static let widthDefaultsKey = "VerticalTabRailWidth"
    static let defaultWidth: Double = 180
    static let compactWidth: Double = 52
    static let minExpandedWidth: Double = 120
    static let maxExpandedWidth: Double = 400
    static let minimumRemainingWidth: Double = 120

    static func width(isExpanded: Bool, preferredWidth: Double) -> Double {
        isExpanded ? min(max(preferredWidth, minExpandedWidth), maxExpandedWidth) : compactWidth
    }

    static func currentOccupiedWidth(
        isExpanded: Bool,
        userDefaults: UserDefaults = .standard
    ) -> Double {
        guard isExpanded else { return compactWidth + 1 }
        let stored = userDefaults.object(forKey: widthDefaultsKey) as? Double ?? defaultWidth
        return width(isExpanded: true, preferredWidth: stored) + Double(SidebarResizeHandle.totalWidth)
    }

    static func dragWidth(
        pointerX: CGFloat,
        containerWidth: CGFloat,
        handleHalfWidth: CGFloat = SidebarResizeHandle.totalWidth / 2
    ) -> Double {
        let proposed = Double(pointerX - handleHalfWidth)
        let upper = containerWidth > 0
            ? min(maxExpandedWidth, Double(containerWidth) - minimumRemainingWidth)
            : maxExpandedWidth
        return min(max(proposed, minExpandedWidth), max(minExpandedWidth, upper))
    }
}

/// A Chrome/Arc-style vertical tab rail rendered along the leading edge of a
/// terminal window. Driven by `WindowTabsModel`, which observes (and mutates)
/// the same native `NSWindowTabGroup` the rest of the app uses.
///
/// Kept as a thin width/resize shell around `VerticalTabRailContent` so live
/// divider drags only resize the outer frame and never re-evaluate section
/// grouping, filesystem lookups, or tab row hierarchies on every drag frame.
struct VerticalTabRail: View {
    /// Named coordinate space anchored on the outer rail+terminal container so
    /// the resize handle reads an absolute pointer X regardless of drag history.
    static let resizeSpace = "leftSidebarResize"

    let model: WindowTabsModel
    var ghostty: Ghostty.App?

    /// Extra top padding to clear the traffic-light buttons when the titlebar
    /// is hidden (the rail then extends to the top of the window).
    var topInset: CGFloat = 0

    /// Full width of the container the rail shares with the terminal, used to
    /// cap dragging so the terminal always retains usable space.
    var containerWidth: CGFloat = 0

    /// Reports drag start/end so the owning terminal window can defer PTY
    /// resizes until pointer release.
    var onResizeStateChange: ((Bool) -> Void)?

    /// Persisted, user-adjustable rail width (written once on drag end so live
    /// drags don't broadcast `UserDefaults` invalidations to every background tab).
    @AppStorage(VerticalTabRailLayout.widthDefaultsKey)
    private var persistedWidth: Double = VerticalTabRailLayout.defaultWidth

    /// Local live width used exclusively while dragging the resize handle.
    @State private var liveWidth: Double?

    @ObservedObject private var visibility = LeftSidebarVisibility.shared

    var body: some View {
        HStack(spacing: 0) {
            VerticalTabRailContent(
                model: model,
                ghostty: ghostty,
                topInset: topInset,
                isExpanded: visibility.isExpanded
            )
            .frame(width: railWidth)

            if visibility.isExpanded {
                SidebarResizeHandle(
                    coordinateSpaceName: Self.resizeSpace,
                    accentColor: TabRailStyle.accent,
                    hairlineColor: TabRailStyle.hairline,
                    onDragStateChange: handleResizeStateChange
                ) { location in
                    // Rail's left edge is pinned to the container's left edge,
                    // so its width is simply the pointer's X coordinate. This is
                    // absolute — no captured base width to leak if a drag is
                    // cancelled, and no feedback oscillation from a local gesture.
                    liveWidth = VerticalTabRailLayout.dragWidth(
                        pointerX: location.x,
                        containerWidth: containerWidth)
                }
            } else {
                Rectangle()
                    .fill(TabRailStyle.hairline)
                    .frame(width: 1)
            }
        }
        .background(.ultraThinMaterial, ignoresSafeAreaEdges: [])
        .background(
            LinearGradient(
                colors: [TabRailStyle.accent.opacity(0.035), TabRailStyle.surface],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            ignoresSafeAreaEdges: []
        )
        .animation(.easeInOut(duration: TabRailCompactMetrics.transitionDuration), value: visibility.isExpanded)
        .onChange(of: visibility.isExpanded) { _, expanded in
            if !expanded, liveWidth != nil {
                handleResizeStateChange(false)
            }
        }
    }

    private var railWidth: Double {
        VerticalTabRailLayout.width(
            isExpanded: visibility.isExpanded,
            preferredWidth: liveWidth ?? persistedWidth
        )
    }

    private func handleResizeStateChange(_ isDragging: Bool) {
        if isDragging {
            onResizeStateChange?(true)
        } else {
            if let committed = liveWidth {
                persistedWidth = committed
                liveWidth = nil
            }
            onResizeStateChange?(false)
        }
    }
}

/// Internal bridge exposing `VerticalTabRailContent` to `TabGroupChromeCoordinator`
/// so a single shared rail instance serves every tab in an `NSWindowTabGroup`.
struct VerticalTabRailContentHost: View {
    let model: WindowTabsModel
    let ghostty: Ghostty.App?
    let topInset: CGFloat
    let isExpanded: Bool

    var body: some View {
        VerticalTabRailContent(
            model: model,
            ghostty: ghostty,
            topInset: topInset,
            isExpanded: isExpanded
        )
    }
}

/// Inner content of `VerticalTabRail`, isolated from live drag width updates
/// so SwiftUI skips re-evaluating tab grouping and rows while the user drags
/// the sidebar edge.
private struct VerticalTabRailContent: View {
    @ObservedObject var model: WindowTabsModel
    let ghostty: Ghostty.App?
    let topInset: CGFloat
    let isExpanded: Bool

    @ObservedObject private var experimental = ExperimentalFeaturesSettings.shared
    @ObservedObject private var railStore = AdeckDaemonRailWorkspaceStore.shared
    @State private var adeckDaemonStreamToken = "rail-\(UUID().uuidString)"
    @State private var isAdeckDaemonStreamAcquired = false

    /// Whether tabs are automatically grouped by their working directory.
    /// On by default; toggled from a tab's right-click menu.
    @AppStorage(verticalTabRailAutoGroupKey) private var autoGroup: Bool = true

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredTab: WindowTabsModel.Tab.ID?
    @State private var hoveredGroupID: String?
    @State private var isSurfaceDropTargeted = false
    @State private var treeGuideLineWidth: CGFloat = CGFloat(SidebarAppearanceSettings.treeGuideWidth())
    @ObservedObject private var gitBranchObserver = GitBranchObserver.shared
    @State private var gitBranchSubscriberID = UUID()
    @StateObject private var subProjectConfigObserver = WorkspaceSubProjectsRailObserver()
    @ObservedObject private var commandKeyMonitor = CommandKeyMonitor.shared
    @State private var hasAcquiredCommandKeyMonitor = false

    /// The user's persisted names and colors for directory groups. Shared, so
    /// renaming a group in one window re-renders the rail in every window.
    @ObservedObject private var groupCustomizations = TabGroupCustomizationStore.shared
    @ObservedObject private var groupCollapseStore = TabGroupCollapseStore.shared

    // Drag-to-reorder state. While `draggingID` is non-nil the rail renders
    // `workingOrder` (a live-reordered copy) instead of `model.tabs`, and the
    // dragged row floats under the cursor.
    @State private var draggingID: WindowTabsModel.Tab.ID?
    @State private var dragTranslation: CGFloat = 0
    @State private var dragStartIndex: Int = 0
    @State private var workingOrder: [WindowTabsModel.Tab] = []

    // Row metrics. Kept in sync with `TabRow`'s frame and the `VStack`
    // spacing so we can map a drag offset to a target index.
    private let rowHeight: CGFloat = 25
    private let rowSpacing: CGFloat = 1
    private var rowStep: CGFloat { rowHeight + rowSpacing }

    /// Tabs to render: the live working copy while dragging, else the model.
    private var displayedTabs: [WindowTabsModel.Tab] {
        draggingID != nil ? workingOrder : model.tabs
    }

    // MARK: Grouped drag-to-reorder state

    // Active in the grouped layout. A group drag reorders whole groups within
    // their host section; a sub-group drag reorders nested sub-project groups
    // within their parent group; a tab drag reorders a tab within its own
    // group (or sub-project group). While any drag is active the rail renders
    // `workingSections` (a live copy).
    @State private var draggingGroupID: String?
    @State private var draggingSubGroupID: String?
    @State private var draggingGroupTabID: WindowTabsModel.Tab.ID?
    @State private var workingSections: [HostSection] = []
    @State private var groupDragTranslation: CGFloat = 0
    @State private var dragStartTabIndex: Int = 0   // within the tab's own group
    @State private var dragStartGroupY: CGFloat = 0 // captured top of the slot
    @State private var dragStartSubGroupY: CGFloat = 0

    /// Name of the coordinate space the grouped drag gestures report cursor
    /// position in, so it maps to a slot regardless of scroll offset.
    private let groupRailSpace = "VerticalTabRail.grouped"

    // Deterministic layout metrics for the grouped list. These must match the
    // frames/spacings rendered by `groupBlock` so the drag math lands on the
    // correct insertion slot.
    private let groupTopPadding: CGFloat = 4   // matches the list's .padding(.top)
    private let groupGap: CGFloat = 4          // matches the VStack spacing
    private let subGroupGap: CGFloat = 2       // spacing between nested sub-project groups
    private let groupHeaderHeight: CGFloat = 26
    private let subGroupHeaderHeight: CGFloat = 24
    private let groupHeaderGap: CGFloat = 1    // header → rows spacing
    private let treeIndentStep: CGFloat = 16
    private let treeGuideCenterX: CGFloat = 12 // centered under header's 12pt chevron (6 + 6)
    private let dividerHeight: CGFloat = 20    // a remote host divider's height

    /// Sections to render: the live working copy while dragging, else derived.
    private var displayedSections: [HostSection] {
        (draggingGroupID != nil || draggingSubGroupID != nil || draggingGroupTabID != nil)
            ? workingSections : sections
    }

    /// Top Y of every group (keyed by `TabGroup.id`) in the current section
    /// layout, used to position the dragged group and locate drop targets.
    private var groupTopByID: [String: CGFloat] {
        var map: [String: CGFloat] = [:]
        var y = groupTopPadding
        for section in displayedSections {
            if section.host != nil { y += dividerHeight + groupGap }
            for group in section.groups {
                map[group.id] = y
                y += blockHeight(group) + groupGap
            }
        }
        return map
    }

    /// Top Y of every nested sub-project group (keyed by `TabGroup.id`) in the
    /// current section layout, used to position a dragged sub-group or tab.
    private var subGroupTopByID: [String: CGFloat] {
        var map: [String: CGFloat] = [:]
        var y = groupTopPadding
        for section in displayedSections {
            if section.host != nil { y += dividerHeight + groupGap }
            for group in section.groups {
                if !groupCollapseStore.isCollapsed(group.id), !group.subGroups.isEmpty {
                    var subY = y + groupHeaderHeight
                    if !group.tabs.isEmpty {
                        subY += groupHeaderGap + rowsHeight(count: group.tabs.count) + subGroupGap
                    } else {
                        subY += groupHeaderGap
                    }
                    for subGroup in group.subGroups {
                        map[subGroup.id] = subY
                        subY += subBlockHeight(subGroup) + subGroupGap
                    }
                }
                y += blockHeight(group) + groupGap
            }
        }
        return map
    }

    var body: some View {
        // Compute grouped sections once per body evaluation and reuse them
        // for both the visible list and git-branch observer key.
        let resolvedSections = sections
        let activeSections = displayedSections(from: resolvedSections)
        let branchPaths = gitBranchPaths(from: resolvedSections)
        let branchRefreshKey = branchPaths.joined(separator: "\u{1}")
        let localPaths = localTabDirectoryPaths
        let watchRefreshKey = localPaths.joined(separator: "\u{1}")

        let isAdeckDaemonEnabled = experimental.adeckDaemonEnabled
        let isPresentingAdeckDaemon = isAdeckDaemonEnabled
            && railStore.isPresentingAdeckDaemon(for: model.anchorWindow)
        let isShowingHistoryPage = isAdeckDaemonEnabled
            && isExpanded
            && railStore.isShowingHistoryPage(for: model.anchorWindow)

        VStack(spacing: 0) {
            if topInset > 0 {
                Color.clear.frame(height: topInset)
            }

            if isShowingHistoryPage {
                AdeckDaemonHistoryRailPage(
                    anchorWindow: model.anchorWindow,
                    ghostty: ghostty
                )
                .transition(.move(edge: .trailing).combined(with: .opacity))
            } else if isExpanded {
                if isAdeckDaemonEnabled {
                    AdeckDaemonActiveRailSection(
                        anchorWindow: model.anchorWindow,
                        ghostty: ghostty
                    )
                    Divider()
                        .opacity(0.6)
                    projectsSectionHeader
                }

                ScrollView {
                    if autoGroup {
                        groupedList(sections: activeSections, suppressSelection: isPresentingAdeckDaemon)
                    } else {
                        flatList(suppressSelection: isPresentingAdeckDaemon)
                    }
                }
            } else {
                if isAdeckDaemonEnabled {
                    AdeckDaemonCompactRailSection(
                        anchorWindow: model.anchorWindow,
                        ghostty: ghostty
                    )
                    Divider()
                        .opacity(0.5)
                        .padding(.horizontal, 8)
                }

                compactList(sections: activeSections, suppressSelection: isPresentingAdeckDaemon)
            }

            if isExpanded,
               !isShowingHistoryPage,
               model.hibernatedTabCount > 0 {
                Divider()
                    .opacity(0.6)
                reclaimedTabsStatusBar
            }

            if !isShowingHistoryPage {
                Divider()
                if isExpanded {
                    newTabButton
                } else {
                    compactNewTabButton
                }
            }
        }
        .animation(.easeInOut(duration: 0.16), value: isShowingHistoryPage)
        .onReceive(NotificationCenter.default.publisher(for: SidebarAppearanceSettings.didChangeNotification)) { _ in
            treeGuideLineWidth = CGFloat(SidebarAppearanceSettings.treeGuideWidth())
        }
        .onReceive(NotificationCenter.default.publisher(for: AdeckSettingsRegistry.didChangeNotification)) { _ in
            treeGuideLineWidth = CGFloat(SidebarAppearanceSettings.treeGuideWidth())
        }
        .overlay {
            if isSurfaceDropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(AdeckHighlight.accent.opacity(0.70), lineWidth: 2)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(
            of: [.ghosttySurfaceId],
            isTargeted: $isSurfaceDropTargeted,
            perform: handleSurfaceDrop)
        .task(id: model.isWindowVisible ? branchRefreshKey : "") {
            gitBranchObserver.setPaths(
                model.isWindowVisible ? branchPaths : [],
                for: gitBranchSubscriberID
            )
        }
        .task(id: model.isWindowVisible ? watchRefreshKey : "") {
            subProjectConfigObserver.setPaths(model.isWindowVisible ? localPaths : [])
        }
        .onReceive(NotificationCenter.default.publisher(for: .ghosttyCommandDidFinish)) { note in
            guard model.isWindowVisible else { return }
            if let surface = note.object as? Ghostty.SurfaceView,
               let pwd = surface.effectivePwd,
               !pwd.isEmpty {
                gitBranchObserver.refreshPath(URL(fileURLWithPath: pwd).standardizedFileURL.path(percentEncoded: false))
            } else {
                gitBranchObserver.refreshNow()
            }
        }
        .onAppear {
            if !hasAcquiredCommandKeyMonitor {
                hasAcquiredCommandKeyMonitor = true
                commandKeyMonitor.acquire()
            }
            syncAdeckDaemonRailLifecycle()
        }
        .onChange(of: model.isWindowVisible) { _, _ in
            syncAdeckDaemonRailLifecycle()
        }
        .onChange(of: experimental.adeckDaemonEnabled) { _, _ in
            syncAdeckDaemonRailLifecycle()
        }
        .onDisappear {
            gitBranchObserver.removeSubscriber(gitBranchSubscriberID)
            subProjectConfigObserver.setPaths([])
            if hasAcquiredCommandKeyMonitor {
                hasAcquiredCommandKeyMonitor = false
                commandKeyMonitor.release()
            }
            releaseAdeckDaemonStreamIfNeeded()
        }
        .sheet(item: $railStore.botSettingsRequest) { request in
            AdeckDaemonBotSettingsSheet(
                bot: request.bot,
                initialTab: request.initialTab,
                onOpenSession: { sessionID in
                    railStore.openSession(sessionID, in: model.anchorWindow, adeckDaemonStore: AdeckDaemonStore.shared)
                },
                onBotSaved: { savedBot in
                    railStore.expandBot(savedBot.id)
                }
            )
        }
    }

    private func syncAdeckDaemonRailLifecycle() {
        if experimental.adeckDaemonEnabled && model.isWindowVisible {
            if !isAdeckDaemonStreamAcquired {
                isAdeckDaemonStreamAcquired = true
                AdeckDaemonStore.shared.acquireEventStream(token: adeckDaemonStreamToken)
            }
            AdeckDaemonStore.shared.preloadLocalSessionsIfNeeded()
            AdeckDaemonStore.shared.refreshBots()
            AdeckDaemonStore.shared.refreshDaemonChannels()
            AdeckDaemonStore.shared.refreshDispatches()
            AdeckDaemonStore.shared.refreshAttentions()
        } else {
            releaseAdeckDaemonStreamIfNeeded()
        }
    }

    private func releaseAdeckDaemonStreamIfNeeded() {
        guard isAdeckDaemonStreamAcquired else { return }
        isAdeckDaemonStreamAcquired = false
        AdeckDaemonStore.shared.releaseEventStream(token: adeckDaemonStreamToken)
    }

    private var projectsSectionHeader: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(String(localized: "Projects"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            if model.tabCount > 0 {
                Text("\(model.tabCount)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 0.5)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 12)
        .padding(.top, 7)
        .padding(.bottom, 2)
        .contentShape(Rectangle())
        .overlay(
            TabContextMenuHost(makeMenu: {
                AdeckDaemonSessionContextMenu.makeProjectsHeaderMenu(
                    model: model,
                    anchorWindow: model.anchorWindow,
                    railStore: railStore
                )
            })
        )
    }

    private func selectProjectTab(_ tab: WindowTabsModel.Tab) {
        railStore.exitAdeckDaemonView(for: model.anchorWindow)
        model.select(tab)
    }

    private func displayedSections(from resolvedSections: [HostSection]) -> [HostSection] {
        (draggingGroupID != nil || draggingSubGroupID != nil || draggingGroupTabID != nil)
            ? workingSections : resolvedSections
    }

    private func compactList(
        sections activeSections: [HostSection],
        suppressSelection: Bool
    ) -> some View {
        ScrollView {
            VStack(spacing: 8) {
                if autoGroup {
                    ForEach(activeSections) { section in
                        ForEach(section.groups) { group in
                            compactGroup(group, suppressSelection: suppressSelection)
                        }
                    }
                } else {
                    compactUngroupedTabs(suppressSelection: suppressSelection)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
        }
        .scrollIndicators(.hidden)
    }

    private func compactGroup(_ group: TabGroup, suppressSelection: Bool) -> some View {
        HStack(spacing: 4) {
            Capsule(style: .continuous)
                .fill(group.color)
                .frame(width: 3)
                .frame(maxHeight: .infinity)

            VStack(spacing: 4) {
                ForEach(group.tabs) { tab in
                    compactTabButton(tab, tint: group.color, suppressSelection: suppressSelection)
                }

                ForEach(group.subGroups) { subGroup in
                    VStack(spacing: 3) {
                        ForEach(subGroup.tabs) { tab in
                            compactTabButton(
                                tab,
                                tint: subGroup.color,
                                size: 28,
                                cornerRadius: 7,
                                suppressSelection: suppressSelection
                            )
                        }
                    }
                    .padding(2)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(nsColor: TabRailAdaptiveColor.cardTopFillNSColor(for: subGroup.nsColor)),
                                        Color(nsColor: TabRailAdaptiveColor.cardBottomFillNSColor),
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(
                                        Color(nsColor: TabRailAdaptiveColor.cardBorderNSColor(for: subGroup.nsColor)),
                                        lineWidth: 1
                                    )
                            )
                    )
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .overlay(
            TabContextMenuHost(makeMenu: { makeGroupContextMenu(group: group, model: model) })
                .frame(width: 10),
            alignment: .leading
        )
    }

    private func compactUngroupedTabs(suppressSelection: Bool) -> some View {
        HStack(spacing: 4) {
            Capsule(style: .continuous)
                .fill(TabRailStyle.accent)
                .frame(width: 3)

            VStack(spacing: 4) {
                ForEach(displayedTabs) { tab in
                    compactTabButton(tab, tint: TabRailStyle.accent, suppressSelection: suppressSelection)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var isDraggingAnyTab: Bool {
        draggingID != nil || draggingGroupID != nil || draggingSubGroupID != nil || draggingGroupTabID != nil
    }

    private func compactTabButton(
        _ tab: WindowTabsModel.Tab,
        tint: Color,
        size: CGFloat = TabRailCompactMetrics.tileSize,
        cornerRadius: CGFloat = TabRailCompactMetrics.tileCornerRadius,
        suppressSelection: Bool = false
    ) -> some View {
        let isEffectivelySelected = tab.isSelected && !suppressSelection
        let state = tab.residencyState
        let fillColor: Color = {
            if isEffectivelySelected { return tint.opacity(TabRailCompactMetrics.selectedFillOpacity) }
            switch state {
            case .hibernated: return Color.indigo.opacity(0.08)
            case .restoredDeferred: return Color.primary.opacity(0.025)
            case .live: return Color.primary.opacity(TabRailCompactMetrics.unselectedFillOpacity)
            }
        }()
        let iconColor: Color = {
            if isEffectivelySelected { return tint }
            switch state {
            case .hibernated: return Color.indigo.opacity(0.88)
            case .restoredDeferred: return Color.secondary.opacity(0.75)
            case .live: return Color.secondary
            }
        }()

        return Button {
            selectProjectTab(tab)
        } label: {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(fillColor)
                    .overlay {
                        switch state {
                        case .live:
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(
                                    isEffectivelySelected ? tint.opacity(TabRailCompactMetrics.selectedBorderOpacity) : Color.clear,
                                    lineWidth: 1)
                        case .hibernated:
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(
                                    isEffectivelySelected ? tint.opacity(0.55) : Color.indigo.opacity(0.42),
                                    style: StrokeStyle(lineWidth: 0.9, dash: [3, 2]))
                        case .restoredDeferred:
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(
                                    isEffectivelySelected ? tint.opacity(0.55) : Color.primary.opacity(0.22),
                                    style: StrokeStyle(lineWidth: 0.9, dash: [3, 2]))
                        }
                    }

                let hint = shortcutHint(tab)
                let compactExecStatus = TabRailAgentResolver.effectiveExecutionStatus(
                    for: tab.title,
                    hookExecutionStatus: tab.agentExecutionStatus
                )
                let compactVisualStatus = TabRailVisualStatus.resolve(
                    hasAgentAttention: tab.hasAgentAttention,
                    hasBell: tab.hasBell,
                    hasUnseenAgentCompletion: tab.hasUnseenAgentCompletion,
                    executionStatus: compactExecStatus,
                    residencyState: state,
                    tabColor: tab.tabColor
                )
                let compactIconSize: CGFloat = size < 30 ? 14 : 16
                let isCompactWorking = compactVisualStatus == .working
                let showCompactTerminalStamp = (tab.agentSource?.isEmpty == false) && !tab.isVisualAgent
                VStack(spacing: size < 30 ? 2.5 : 3.0) {
                    ZStack(alignment: .bottomTrailing) {
                        if let source = tab.agentSource, !source.isEmpty {
                            AgentBrandIcon(
                                source: source,
                                size: isCompactWorking ? compactIconSize - 1.5 : compactIconSize
                            )
                        } else {
                            Image(systemName: "terminal")
                                .font(.system(
                                    size: size < 30 ? 11 : TabRailCompactMetrics.iconFontSize,
                                    weight: isEffectivelySelected ? .semibold : .regular))
                                .foregroundStyle(iconColor)
                        }
                        if showCompactTerminalStamp {
                            TabRailTerminalMicroStampView(isSelected: isEffectivelySelected)
                                .offset(x: 2.5, y: 1.5)
                        }
                    }
                    if isCompactWorking {
                        HStack(spacing: 2) {
                            ForEach(0..<3, id: \.self) { idx in
                                Circle()
                                    .fill(TabRailAdaptiveColor.runningGreenColor.opacity(idx == 1 ? 0.85 : 0.45))
                                    .frame(width: 2.5, height: 2.5)
                            }
                        }
                    }
                }
                .opacity((hint == nil ? 1.0 : 0.18) * (tab.isReclaimed ? 0.48 : 1.0))
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let hint {
                    CommandShortcutKeycapBadge(shortcut: hint, style: .overlay, compact: true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if compactVisualStatus != .working, let statusColor = compactStatusColor(tab) {
                    Circle()
                        .fill(statusColor)
                        .frame(
                            width: TabRailCompactMetrics.statusDotSize,
                            height: TabRailCompactMetrics.statusDotSize)
                        .padding(size < 30 ? 3 : TabRailCompactMetrics.statusDotPadding)
                }
            }
            .frame(width: size, height: size)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(VerticalTabRail.displayTitle(tab.title, agentSessionTitle: tab.agentSessionTitle))
        .accessibilityValue(state.accessibilityStatusLabel ?? "")
        .modifier(TabRailHoverDetailModifier(
            tabWindow: tab.window,
            isDisabled: isDraggingAnyTab))
        .overlay(TabContextMenuHost(
            makeMenu: { makeTabContextMenu(tab: tab, model: model) }))
    }

    private func compactStatusColor(_ tab: WindowTabsModel.Tab) -> Color? {
        TabRailCompactMetrics.statusColor(
            hasAgentAttention: tab.hasAgentAttention,
            agentExecutionStatus: tab.agentExecutionStatus,
            hasBell: tab.hasBell,
            hasUnseenAgentCompletion: tab.hasUnseenAgentCompletion,
            tabDisplayColor: tab.tabColor.adaptiveGroupColor
        )
    }

    private var compactNewTabButton: some View {
        Button {
            railStore.exitAdeckDaemonView(for: model.anchorWindow)
            model.newTab()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: TabRailCompactMetrics.newTabIconSize, weight: .semibold))
                .frame(width: TabRailCompactMetrics.tileSize, height: TabRailCompactMetrics.tileSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(
            ShortcutTooltipFormatter.tooltip(
                String(localized: "New Tab"),
                ghosttyAction: "new_tab",
                fallback: "⌘T"
            )
        )
        .commandShortcutOverlayBadge(
            ShortcutTooltipFormatter.shortcutDisplay(
                forGhosttyAction: "new_tab",
                fallback: "⌘T",
                config: ghostty?.config
            ),
            style: .overlay,
            alignment: .center,
            compact: true
        )
        .padding(.vertical, TabRailCompactMetrics.newTabVerticalPadding)
    }

    private func handleSurfaceDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }

        _ = provider.loadTransferable(type: Ghostty.SurfaceView.self) { result in
            guard case .success(let surface) = result else { return }
            DispatchQueue.main.async {
                model.newTab(from: surface)
            }
        }

        return true
    }

    // MARK: Flat list (drag-to-reorder)

    /// The ungrouped list: a flat, drag-reorderable column of tabs. Used when
    /// directory auto-grouping is turned off.
    private func flatList(suppressSelection: Bool) -> some View {
        VStack(spacing: rowSpacing) {
            ForEach(Array(displayedTabs.enumerated()), id: \.element.id) { item in
                let tab = item.element
                TabRow(
                    tab: tab,
                    displayTitles: displayTitles(tab),
                    isHovered: hoveredTab == tab.id,
                    shortcutHint: shortcutHint(tab),
                    suppressSelection: suppressSelection,
                    onSelect: { selectProjectTab(tab) },
                    onClose: {
                        TabHoverDetailController.shared.dismiss()
                        model.close(tab)
                    })
                .modifier(TabRailHoverDetailModifier(
                    tabWindow: tab.window,
                    isDisabled: isDraggingAnyTab))
                .overlay(TabContextMenuHost(
                    makeMenu: { makeTabContextMenu(tab: tab, model: model) }))
                .offset(y: dragOffset(for: tab, at: item.offset))
                .zIndex(draggingID == tab.id ? 1 : 0)
                .opacity(draggingID == tab.id ? 0.85 : 1)
                .onHover { hovering in
                    hoveredTab = hovering ? tab.id : (hoveredTab == tab.id ? nil : hoveredTab)
                }
                .highPriorityGesture(reorderGesture(for: tab))
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
    }

    // MARK: Grouped list (by working directory)

    /// Tabs sectioned by host (local first, then each remote host behind a
    /// labeled divider), and within each section grouped by working directory.
    /// Group headers drag to reorder groups within their section; rows drag to
    /// reorder within their own group.
    private func groupedList(
        sections activeSections: [HostSection],
        suppressSelection: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: groupGap) {
            ForEach(activeSections) { section in
                if let host = section.host {
                    hostDivider(host, groups: section.groups)
                }
                ForEach(section.groups) { group in
                    groupBlock(group, suppressSelection: suppressSelection)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, groupTopPadding)
        .coordinateSpace(name: groupRailSpace)
    }

    /// A separator marking the start of a remote host's terminals, showing
    /// aggregate remote agent status counts and a one-click action to install
    /// enhanced AdeckHUD hooks over an active ControlMaster socket.
    private func hostDivider(_ host: String, groups: [TabGroup]) -> some View {
        let activeMeta: SSHSessionMetadata? = groups
            .flatMap { $0.tabs + $0.subGroups.flatMap(\.tabs) }
            .compactMap { tab -> SSHSessionMetadata? in
                let controller = tab.window.windowController as? BaseTerminalController
                guard let sid = (controller?.focusedSurface ?? controller?.surfaceTree.first)?.id.uuidString,
                      let meta = SSHControlSessionStore.load(forSurfaceId: sid),
                      SSHControlSessionStore.hasLiveControlSocket(meta.controlPath) else {
                    return nil
                }
                return meta
            }
            .first
        let hasEnhancedHooks = AdeckHUDManager.shared.hasEnhancedHooksInstalled(
            matchingIdentifiers: [host, activeMeta?.alias, activeMeta?.hostKey, activeMeta?.hostname]
        )
        let counts: (active: Int, waiting: Int, total: Int) = hasEnhancedHooks
            ? AdeckHUDManager.shared.remoteHostAgentCounts(forHostLabel: host)
            : (active: 0, waiting: 0, total: 0)

        return HStack(spacing: 6) {
            Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
            HStack(spacing: 4) {
                Image(systemName: "network").font(.system(size: 9))
                Text(host)
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if counts.total > 0 {
                    HStack(spacing: 2) {
                        Circle()
                            .fill(
                                counts.waiting > 0
                                    ? TabRailAdaptiveColor.waitingOrangeColor
                                    : (counts.active > 0 ? TabRailAdaptiveColor.runningGreenColor : Color.secondary.opacity(0.6))
                            )
                            .frame(width: 5, height: 5)
                        Text("\(counts.active > 0 ? counts.active : counts.total)")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                }
                if !hasEnhancedHooks, let meta = activeMeta, let sock = meta.controlPath {
                    Button {
                        Task { @MainActor in
                            _ = await AdeckHUDManager.shared.enableEnhancedHooksOverControlSocket(
                                alias: meta.alias,
                                hostKey: meta.hostKey,
                                user: meta.user,
                                hostname: meta.hostname,
                                port: meta.port,
                                controlSocketPath: sock
                            )
                        }
                    } label: {
                        Image(systemName: "sparkles")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(AdeckHighlight.foreground)
                    .help(String(localized: "Enable Enhanced Agent Hooks on this SSH host"))
                }
            }
            .foregroundStyle(.secondary)
            .layoutPriority(1)
            Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
        }
        .frame(height: dividerHeight)
        .contentShape(Rectangle())
        .help(host)
        .contextMenu {
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(host, forType: .string)
            } label: {
                Label(String(localized: "Copy Hostname"), systemImage: "doc.on.doc")
            }
            Divider()
            Button(role: .destructive) {
                let windows = groups.flatMap(\.allTabs).map(\.window)
                let anchor = model.tabs.first(where: \.isSelected)?.window ?? windows.first
                GroupCloseActions.close(
                    windows,
                    anchor: anchor,
                    messageText: String(format: String(localized: "Close All Tabs on %@?"), host),
                    informativeText: String(localized: "At least one tab on this host still has a running process. If you close them the processes will be killed."),
                    actionName: String(localized: "Close All Tabs on Host")
                )
            } label: {
                Label(String(localized: "Close All Tabs on Host"), systemImage: "xmark")
            }
        }
    }

    /// One directory group rendered as a borderless native tree cluster matching
    /// the Bots roster: transparent header, colored vertical guide line centered
    /// beneath the disclosure chevron, direct tab rows, and nested sub-projects.
    @ViewBuilder
    private func groupBlock(_ group: TabGroup, suppressSelection: Bool) -> some View {
        let isCollapsed = groupCollapseStore.isCollapsed(group.id)
        let containsSelected = !suppressSelection && group.allTabs.contains(where: \.isSelected)
        let containsDraggingTab = group.allTabs.contains { $0.id == draggingGroupTabID }
        let containsDraggingSubGroup = group.subGroups.contains { $0.id == draggingSubGroupID }
        let isDraggingSelf = draggingGroupID == group.id
        VStack(alignment: .leading, spacing: groupHeaderGap) {
            groupHeader(
                group,
                isSubGroup: false,
                isCollapsed: isCollapsed,
                containsSelected: containsSelected
            )
            .frame(height: groupHeaderHeight)
            .contentShape(Rectangle())
            .overlay(TabContextMenuHost(
                makeMenu: { makeGroupContextMenu(group: group, model: model) }))
            .highPriorityGesture(groupReorderGesture(for: group))

            if !isCollapsed && (!group.tabs.isEmpty || !group.subGroups.isEmpty) {
                VStack(alignment: .leading, spacing: 0) {
                    if !group.tabs.isEmpty {
                        VStack(spacing: rowSpacing) {
                            ForEach(group.tabs) { tab in
                                groupTabRow(
                                    tab,
                                    parentGroupID: group.id,
                                    subGroupID: nil,
                                    suppressSelection: suppressSelection
                                )
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if !group.subGroups.isEmpty {
                        VStack(alignment: .leading, spacing: subGroupGap) {
                            ForEach(group.subGroups) { subGroup in
                                subGroupBlock(subGroup, in: group, suppressSelection: suppressSelection)
                            }
                        }
                        .padding(.top, group.tabs.isEmpty ? 0 : subGroupGap)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.leading, treeIndentStep)
                .overlay(alignment: .leading) {
                    if treeGuideLineWidth > 0 {
                        Capsule(style: .continuous)
                            .fill(group.color.opacity(Double(TabRailAdaptiveColor.treeGuideAlpha(
                                isDark: colorScheme == .dark,
                                isActive: containsSelected
                            ))))
                            .frame(width: treeGuideLineWidth)
                            .padding(.leading, max(0, treeGuideCenterX - treeGuideLineWidth * 0.5))
                            .padding(.vertical, 3)
                    }
                }
                .padding(.bottom, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background {
            if isDraggingSelf {
                floatingGroupDragBackground(cornerRadius: 8)
            }
        }
        .offset(y: groupDragOffset(for: group))
        .zIndex(isDraggingSelf ? 2 : ((containsDraggingTab || containsDraggingSubGroup) ? 1 : 0))
        .opacity(isDraggingSelf ? 0.94 : 1)
    }

    /// A nested sub-project group indented inside its parent project tree with
    /// its own colored vertical guide line.
    @ViewBuilder
    private func subGroupBlock(
        _ subGroup: TabGroup,
        in parentGroup: TabGroup,
        suppressSelection: Bool
    ) -> some View {
        let isCollapsed = groupCollapseStore.isCollapsed(subGroup.id)
        let containsSelected = !suppressSelection && subGroup.allTabs.contains(where: \.isSelected)
        let containsDraggingTab = subGroup.tabs.contains { $0.id == draggingGroupTabID }
        let isDraggingSelf = draggingSubGroupID == subGroup.id
        VStack(alignment: .leading, spacing: groupHeaderGap) {
            groupHeader(
                subGroup,
                isSubGroup: true,
                isCollapsed: isCollapsed,
                containsSelected: containsSelected
            )
            .frame(height: subGroupHeaderHeight)
            .contentShape(Rectangle())
            .overlay(TabContextMenuHost(
                makeMenu: { makeGroupContextMenu(group: subGroup, model: model) }))
            .highPriorityGesture(subGroupReorderGesture(for: subGroup, in: parentGroup))

            if !isCollapsed && !subGroup.tabs.isEmpty {
                VStack(spacing: rowSpacing) {
                    ForEach(subGroup.tabs) { tab in
                        groupTabRow(
                            tab,
                            parentGroupID: parentGroup.id,
                            subGroupID: subGroup.id,
                            suppressSelection: suppressSelection
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, treeIndentStep)
                .overlay(alignment: .leading) {
                    if treeGuideLineWidth > 0 {
                        Capsule(style: .continuous)
                            .fill(subGroup.color.opacity(Double(TabRailAdaptiveColor.treeGuideAlpha(
                                isDark: colorScheme == .dark,
                                isActive: containsSelected
                            ))))
                            .frame(width: treeGuideLineWidth)
                            .padding(.leading, max(0, treeGuideCenterX - treeGuideLineWidth * 0.5))
                            .padding(.vertical, 3)
                    }
                }
            }
        }
        .background {
            if isDraggingSelf {
                floatingGroupDragBackground(cornerRadius: 7)
            }
        }
        .offset(y: subGroupDragOffset(for: subGroup))
        .zIndex(isDraggingSelf ? 2 : (containsDraggingTab ? 1 : 0))
        .opacity(isDraggingSelf ? 0.94 : 1)
    }

    private func groupTabRow(
        _ tab: WindowTabsModel.Tab,
        parentGroupID: String,
        subGroupID: String?,
        suppressSelection: Bool
    ) -> some View {
        TabRow(
            tab: tab,
            displayTitles: displayTitles(tab),
            isHovered: hoveredTab == tab.id,
            shortcutHint: shortcutHint(tab),
            suppressSelection: suppressSelection,
            onSelect: { selectProjectTab(tab) },
            onClose: {
                TabHoverDetailController.shared.dismiss()
                model.close(tab)
            })
        .modifier(TabRailHoverDetailModifier(
            tabWindow: tab.window,
            isDisabled: isDraggingAnyTab))
        .overlay(TabContextMenuHost(
            makeMenu: { makeTabContextMenu(tab: tab, model: model) }))
        .offset(y: tabDragOffset(for: tab))
        .zIndex(draggingGroupTabID == tab.id ? 1 : 0)
        .opacity(draggingGroupTabID == tab.id ? 0.85 : 1)
        .onHover { hovering in
            hoveredTab = hovering ? tab.id : (hoveredTab == tab.id ? nil : hoveredTab)
        }
        .highPriorityGesture(tabReorderGesture(
            for: tab,
            parentGroupID: parentGroupID,
            subGroupID: subGroupID))
    }

    private func floatingGroupDragBackground(cornerRadius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color(nsColor: .underPageBackgroundColor).opacity(0.95))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.11), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.24), radius: 10, x: 0, y: 3)
    }

    private func groupHeader(
        _ group: TabGroup,
        isSubGroup: Bool,
        isCollapsed: Bool,
        containsSelected: Bool
    ) -> some View {
        let isHovered = hoveredGroupID == group.id
        let allTabs = group.allTabs
        let hasAttention = allTabs.contains { $0.hasAgentAttention || $0.agentExecutionStatus == .waiting }
        let hasWorking = allTabs.contains { $0.agentExecutionStatus == .working }
        return HStack(spacing: 5) {
            Button {
                groupCollapseStore.toggleCollapsed(group.id)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(isHovered ? Color.secondary : Color.secondary.opacity(0.65))
                        .frame(width: 12, height: 18)

                    Image(systemName: "folder.fill")
                        .font(.system(size: isSubGroup ? 10.5 : 11.5))
                        .foregroundStyle(group.color)
                        .frame(width: isSubGroup ? 12 : 13)

                    Text(group.label)
                        .font(.system(size: isSubGroup ? 11.5 : 12, weight: (isCollapsed && containsSelected) ? .semibold : .medium))
                        .foregroundStyle(
                            (isSubGroup && !(isCollapsed && containsSelected))
                                ? Color.primary.opacity(0.84)
                                : Color.primary
                        )
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let gitPath = group.gitPath,
                       let branchName = gitBranchObserver.branchesByPath[gitPath] {
                        Text(branchName)
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                TabRailAdaptiveColor.neutralBranchBadgeFillColor,
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                            )
                            .help("Current Git branch: \(branchName)")
                            .accessibilityLabel("Current Git branch")
                            .accessibilityValue(branchName)
                    }

                    Spacer(minLength: 4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isHovered {
                Button {
                    groupCollapseStore.expand(group.id)
                    railStore.exitAdeckDaemonView(for: model.anchorWindow)
                    model.newTab(in: group)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .background(
                            Color.primary.opacity(0.07),
                            in: RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .help(String(localized: "New Tab in This Project"))
            } else if isCollapsed && hasAttention {
                Circle()
                    .fill(TabRailAdaptiveColor.waitingOrangeColor)
                    .frame(width: 6, height: 6)
                    .padding(.trailing, 2)
            } else if isCollapsed && hasWorking {
                Circle()
                    .fill(TabRailAdaptiveColor.runningGreenColor)
                    .frame(width: 5.5, height: 5.5)
                    .padding(.trailing, 2)
            } else if !allTabs.isEmpty {
                Text("\(allTabs.count)")
                    .font(.system(size: 10.5, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(Color.secondary.opacity(0.72))
                    .padding(.trailing, 2)
            }
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: isSubGroup ? 6 : 6.5, style: .continuous)
                .fill(
                    (isCollapsed && containsSelected)
                        ? AdeckHighlight.accent.opacity(0.14)
                        : (isHovered ? Color.primary.opacity(0.055) : Color.clear)
                )
        )
        .onHover { hovering in
            hoveredGroupID = hovering ? group.id : (hoveredGroupID == group.id ? nil : hoveredGroupID)
        }
        .help(group.fullPath.isEmpty ? group.label : group.fullPath)
    }

    private func gitBranchPaths(from resolvedSections: [HostSection]) -> [String] {
        Array(Set(resolvedSections.flatMap { section in
            section.groups.flatMap { group in
                [group.gitPath].compactMap { $0 } + group.subGroups.compactMap(\.gitPath)
            }
        }))
        .sorted()
    }

    private var localTabDirectoryPaths: [String] {
        Array(Set(model.tabs.compactMap { tab -> String? in
            guard remoteHost(tab) == nil else { return nil }
            let path = groupPath(tab)
            return path.hasPrefix("/") ? path : nil
        }))
        .sorted()
    }

    /// The remote host a tab is on, or `nil` when it's local (its title host
    /// matches this machine, or the title has no `user@host:` prefix).
    private func remoteHost(_ tab: WindowTabsModel.Tab) -> String? {
        VerticalTabRail.remoteHost(for: tab)
    }

    /// The directory used to group a tab. Local tabs use the live pwd (OSC 7).
    /// Remote tabs have no reliable pwd, so we fall back to the path parsed
    /// from their `user@host:path` title.
    private func groupPath(_ tab: WindowTabsModel.Tab) -> String {
        VerticalTabRail.groupPath(for: tab)
    }

    /// The shortcut hint to show on a row's trailing edge: the tab's rendered
    /// key equivalent (e.g. `⌘1`), but only while ⌘ is held and this window's
    /// tab group is key. `nil` otherwise, so the hint stays hidden until the
    /// user reaches for the modifier.
    private func shortcutHint(_ tab: WindowTabsModel.Tab) -> String? {
        guard commandKeyMonitor.isCommandHeld,
              isTabGroupKey else { return nil }
        let collapsedIDs: Set<String> = (autoGroup && isExpanded)
            ? groupCollapseStore.collapsedGroupIDs
            : []
        return model.shortcutHint(
            for: tab,
            autoGroup: autoGroup,
            excludingCollapsedGroupIDs: collapsedIDs
        )
    }

    private var isTabGroupKey: Bool {
        guard let anchor = model.anchorWindow else { return false }
        let scope = CommandKeyMonitor.keyScope(for: anchor)
        if commandKeyMonitor.activeKeyScope == scope {
            return true
        }
        // Fallback before the monitor has observed its first key notification.
        return commandKeyMonitor.activeKeyScope == .none
            && CommandKeyMonitor.keyScope(for: NSApp.keyWindow) == scope
    }

    /// Titles shown inside a rail row. Split tabs show one segment per surface,
    /// separated by a visible `|`; the focused segment gets priority in layout.
    private func displayTitles(_ tab: WindowTabsModel.Tab) -> [TabRow.TitleSegment] {
        // Honor explicit manual tab rename even when the tab has split panes.
        if let overrideTitle = (tab.window.windowController as? BaseTerminalController)?
            .titleOverride?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !overrideTitle.isEmpty {
            return [.init(
                id: "override",
                text: overrideTitle,
                isFocused: true,
                agentSource: tab.agentSource,
                isVisualAgent: tab.isVisualAgent,
                synthesizedStatus: TabRailAgentResolver.effectiveExecutionStatus(
                    for: tab.title,
                    hookExecutionStatus: tab.agentExecutionStatus
                ))]
        }

        let surfaceTitles = tab.surfaceTitles
        guard surfaceTitles.count > 1 else {
            return [.init(
                id: "window",
                text: TabRailAgentResolver.railRowDisplayTitle(tab.title, agentSessionTitle: tab.agentSessionTitle),
                isFocused: true,
                agentSource: surfaceTitles.first?.agentSource ?? tab.agentSource,
                isVisualAgent: tab.isVisualAgent || surfaceTitles.first?.isVisualAgent == true,
                synthesizedStatus: TabRailAgentResolver.effectiveExecutionStatus(
                    for: surfaceTitles.first?.title ?? tab.title,
                    hookExecutionStatus: tab.agentExecutionStatus ?? surfaceTitles.first?.agentExecutionStatus
                ))]
        }

        let focusedID = surfaceTitles.first(where: \.isFocused)?.id ?? surfaceTitles.first?.id
        return surfaceTitles.map { surfaceTitle in
            .init(
                id: surfaceTitle.id.uuidString,
                text: TabRailAgentResolver.railRowDisplayTitle(
                    surfaceTitle.title,
                    agentSessionTitle: surfaceTitle.agentSessionTitle),
                isFocused: surfaceTitle.id == focusedID,
                agentSource: surfaceTitle.agentSource,
                isVisualAgent: surfaceTitle.isVisualAgent,
                synthesizedStatus: TabRailAgentResolver.effectiveExecutionStatus(
                    for: surfaceTitle.title,
                    hookExecutionStatus: surfaceTitle.agentExecutionStatus
                ))
        }
    }

    /// Tabs sectioned by host: a single local section first (always on top),
    /// then one section per remote host in first-appearance order.
    private var sections: [HostSection] {
        _ = subProjectConfigObserver.revision
        var localTabs: [WindowTabsModel.Tab] = []
        var remoteOrder: [String] = []
        var remoteTabs: [String: [WindowTabsModel.Tab]] = [:]
        for tab in model.tabs {
            if let host = remoteHost(tab) {
                if remoteTabs[host] == nil {
                    remoteOrder.append(host)
                    remoteTabs[host] = []
                }
                remoteTabs[host]?.append(tab)
            } else {
                localTabs.append(tab)
            }
        }

        var result: [HostSection] = []
        var usedColorSlots: Set<Int> = []
        if !localTabs.isEmpty {
            result.append(HostSection(
                id: "\u{1}local",
                host: nil,
                groups: buildGroups(localTabs, host: nil, usedColorSlots: &usedColorSlots)))
        }
        for host in remoteOrder {
            result.append(HostSection(
                id: host,
                host: host,
                groups: buildGroups(remoteTabs[host] ?? [], host: host, usedColorSlots: &usedColorSlots)))
        }
        return result
    }

    /// Buckets a section's tabs by working directory, preserving first-
    /// appearance order. Local tabs belonging to configured sub-projects are
    /// further bucketed into nested `TabGroup` cards wrapped inside their
    /// parent workspace group. `host` namespaces the group ids so identical
    /// paths on different hosts stay distinct in `ForEach`.
    private func buildGroups(
        _ tabs: [WindowTabsModel.Tab],
        host: String?,
        usedColorSlots: inout Set<Int>
    ) -> [TabGroup] {
        let assignments: [WorkspaceGroupAssignment]
        if host == nil {
            assignments = WorkspaceSubProjectGrouping.resolveAssignments(
                for: tabs.map { groupPath($0) }
            )
        } else {
            assignments = tabs.map {
                WorkspaceGroupAssignment(groupPath: groupPath($0), subProject: nil)
            }
        }

        var order: [String] = []
        var directBuckets: [String: [WindowTabsModel.Tab]] = [:]
        var subOrderByGroup: [String: [String]] = [:]
        var subProjectByPath: [String: [String: WorkspaceProject]] = [:]
        var subBucketsByGroup: [String: [String: [WindowTabsModel.Tab]]] = [:]

        for (tab, assignment) in zip(tabs, assignments) {
            let key = assignment.groupPath
            if directBuckets[key] == nil {
                order.append(key)
                directBuckets[key] = []
            }
            if let subProject = assignment.subProject {
                let subKey = subProject.path
                if subBucketsByGroup[key]?[subKey] == nil {
                    subOrderByGroup[key, default: []].append(subKey)
                    subProjectByPath[key, default: [:]][subKey] = subProject
                    subBucketsByGroup[key, default: [:]][subKey] = []
                }
                subBucketsByGroup[key]?[subKey]?.append(tab)
            } else {
                directBuckets[key]?.append(tab)
            }
        }
        let prefix = host ?? "\u{1}local"
        var groups: [TabGroup] = []
        for key in order {
            let persistenceKey = TabGroupCustomizationStore.key(path: key, host: host)
            let customColor = groupCustomizations.color(for: persistenceKey)

            // A color the user picked must not consume an automatic palette
            // slot, or the remaining groups would skip a hue nobody is using.
            let nsColor: NSColor
            if let picked = customColor.adaptiveGroupColor {
                nsColor = picked
            } else {
                nsColor = VerticalTabRail.groupNSColor(for: key, host: host, usedSlots: &usedColorSlots)
            }

            var subGroups: [TabGroup] = []
            for subKey in subOrderByGroup[key] ?? [] {
                guard let subProject = subProjectByPath[key]?[subKey],
                      let subTabs = subBucketsByGroup[key]?[subKey],
                      !subTabs.isEmpty else { continue }
                let subPersistenceKey = TabGroupCustomizationStore.key(path: subKey, host: host)
                let subCustomColor = groupCustomizations.color(for: subPersistenceKey)
                let subNSColor: NSColor
                if let picked = subCustomColor.adaptiveGroupColor {
                    subNSColor = picked
                } else {
                    subNSColor = VerticalTabRail.groupNSColor(for: subKey, host: host, usedSlots: &usedColorSlots)
                }

                subGroups.append(TabGroup(
                    id: "\(prefix)\u{1}\(key)\u{1}sub\u{1}\(subKey)",
                    persistenceKey: subPersistenceKey,
                    label: groupCustomizations.name(for: subPersistenceKey) ?? subProject.name,
                    fullPath: subProject.displayPath,
                    gitPath: VerticalTabRail.localGitPath(for: subKey, host: host),
                    nsColor: subNSColor,
                    customColor: subCustomColor,
                    tabs: subTabs,
                    subGroups: [],
                    parentWorkspacePath: VerticalTabRail.localGitPath(for: key, host: host)))
            }

            groups.append(TabGroup(
                id: "\(prefix)\u{1}\(key.isEmpty ? "\u{1}ungrouped" : key)",
                persistenceKey: persistenceKey,
                label: groupCustomizations.name(for: persistenceKey) ?? VerticalTabRail.groupLabel(for: key),
                fullPath: key.isEmpty ? "" : key.abbreviatedPath,
                gitPath: VerticalTabRail.localGitPath(for: key, host: host),
                nsColor: nsColor,
                customColor: customColor,
                tabs: directBuckets[key] ?? [],
                subGroups: subGroups))
        }
        return groups
    }

    // MARK: Drag-to-reorder

    /// Vertical offset for a row. Only the dragged row is offset; it floats so
    /// its top tracks the cursor relative to its current slot.
    private func dragOffset(for tab: WindowTabsModel.Tab, at index: Int) -> CGFloat {
        guard draggingID == tab.id else { return 0 }
        return CGFloat(dragStartIndex - index) * rowStep + dragTranslation
    }

    private func reorderGesture(for tab: WindowTabsModel.Tab) -> some Gesture {
        // `minimumDistance` keeps plain clicks (selection, close button) working;
        // the drag only engages once the pointer moves enough to be intentional.
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                if draggingID == nil {
                    guard model.tabs.count > 1 else { return }
                    draggingID = tab.id
                    workingOrder = model.tabs
                    dragStartIndex = workingOrder.firstIndex { $0.id == tab.id } ?? 0
                }
                guard draggingID == tab.id else { return }
                dragTranslation = value.translation.height
                updateWorkingOrder()
            }
            .onEnded { _ in
                guard let id = draggingID,
                      let finalIndex = workingOrder.firstIndex(where: { $0.id == id }) else {
                    resetDrag()
                    return
                }
                model.moveTab(id: id, toIndex: finalIndex)
                resetDrag()
            }
    }

    /// Re-position the dragged tab within `workingOrder` based on the current
    /// drag offset so the surrounding rows animate out of the way.
    private func updateWorkingOrder() {
        guard let id = draggingID,
              let currentIndex = workingOrder.firstIndex(where: { $0.id == id }) else { return }
        let visualTop = CGFloat(dragStartIndex) * rowStep + dragTranslation
        let proposed = Int((visualTop / rowStep).rounded())
        let target = max(0, min(proposed, workingOrder.count - 1))
        guard target != currentIndex else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            let moved = workingOrder.remove(at: currentIndex)
            workingOrder.insert(moved, at: target)
        }
    }

    private func resetDrag() {
        draggingID = nil
        dragTranslation = 0
        workingOrder = []
    }

    // MARK: Grouped drag-to-reorder

    private func rowsHeight(count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        return CGFloat(count) * rowHeight + CGFloat(count - 1) * rowSpacing
    }

    private func subBlockHeight(_ subGroup: TabGroup) -> CGFloat {
        guard !groupCollapseStore.isCollapsed(subGroup.id), !subGroup.tabs.isEmpty else {
            return subGroupHeaderHeight
        }
        return subGroupHeaderHeight + groupHeaderGap + rowsHeight(count: subGroup.tabs.count)
    }

    private func subGroupsHeight(_ subGroups: [TabGroup]) -> CGFloat {
        guard !subGroups.isEmpty else { return 0 }
        let blocks = subGroups.reduce(CGFloat(0)) { $0 + subBlockHeight($1) }
        return blocks + CGFloat(subGroups.count - 1) * subGroupGap
    }

    /// Laid-out height of a group tree cluster (header + optional indented direct
    /// rows + nested sub-projects), excluding the inter-group gap. Must match
    /// `groupBlock`'s frames.
    private func blockHeight(_ group: TabGroup) -> CGFloat {
        guard !groupCollapseStore.isCollapsed(group.id),
              (!group.tabs.isEmpty || !group.subGroups.isEmpty) else {
            return groupHeaderHeight
        }
        var content = groupHeaderHeight + groupHeaderGap + 2
        if !group.tabs.isEmpty {
            content += rowsHeight(count: group.tabs.count)
        }
        if !group.subGroups.isEmpty {
            content += (group.tabs.isEmpty ? 0 : subGroupGap) + subGroupsHeight(group.subGroups)
        }
        return content
    }

    /// Offset for the dragged group so it tracks the cursor while neighbors
    /// reflow into its vacated slot.
    private func groupDragOffset(for group: TabGroup) -> CGFloat {
        guard draggingGroupID == group.id else { return 0 }
        return dragStartGroupY + groupDragTranslation - (groupTopByID[group.id] ?? groupTopPadding)
    }

    /// Offset for a dragged nested sub-project group within its parent frame.
    private func subGroupDragOffset(for subGroup: TabGroup) -> CGFloat {
        guard draggingSubGroupID == subGroup.id else { return 0 }
        return dragStartSubGroupY + groupDragTranslation - (subGroupTopByID[subGroup.id] ?? dragStartSubGroupY)
    }

    /// Offset for the dragged tab so it floats under the cursor relative to its
    /// (re-animating) slot within its owning group or sub-project group.
    private func tabDragOffset(for tab: WindowTabsModel.Tab) -> CGFloat {
        guard draggingGroupTabID == tab.id else { return 0 }
        for group in displayedSections.flatMap(\.groups) {
            if let ti = group.tabs.firstIndex(where: { $0.id == tab.id }) {
                return CGFloat(dragStartTabIndex - ti) * rowStep + groupDragTranslation
            }
            for subGroup in group.subGroups {
                if let ti = subGroup.tabs.firstIndex(where: { $0.id == tab.id }) {
                    return CGFloat(dragStartTabIndex - ti) * rowStep + groupDragTranslation
                }
            }
        }
        return 0
    }

    /// The section index in `workingSections` holding the group with `groupID`.
    private func sectionIndex(ofGroup groupID: String) -> Int? {
        workingSections.firstIndex { $0.groups.contains { $0.id == groupID } }
    }

    // Group headers: reorder whole groups within their host section.

    private func groupReorderGesture(for group: TabGroup) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(groupRailSpace))
            .onChanged { value in
                if draggingGroupID == nil && draggingSubGroupID == nil && draggingGroupTabID == nil {
                    // Only start if there's another group in the same section to
                    // swap with (groups don't cross host sections).
                    guard let section = sections.first(
                            where: { $0.groups.contains { $0.id == group.id } }),
                          section.groups.count > 1 else { return }
                    workingSections = sections
                    draggingGroupID = group.id
                    dragStartGroupY = groupTopByID[group.id] ?? groupTopPadding
                }
                guard draggingGroupID == group.id else { return }
                groupDragTranslation = value.translation.height
                updateGroupOrder(cursorY: value.location.y)
            }
            .onEnded { _ in
                if draggingGroupID != nil {
                    model.applyOrder(flattenedIDs())
                }
                resetGroupedDrag()
            }
    }

    private func updateGroupOrder(cursorY: CGFloat) {
        guard let id = draggingGroupID,
              let si = sectionIndex(ofGroup: id),
              let current = workingSections[si].groups.firstIndex(where: { $0.id == id })
        else { return }
        let groups = workingSections[si].groups
        // Y of the first group in this section.
        var y = groupTopPadding
        for j in 0..<si {
            if workingSections[j].host != nil { y += dividerHeight + groupGap }
            for g in workingSections[j].groups { y += blockHeight(g) + groupGap }
        }
        if workingSections[si].host != nil { y += dividerHeight + groupGap }
        // Find the target slot within the section.
        var target = groups.count - 1
        for i in 0..<groups.count {
            let h = blockHeight(groups[i])
            if cursorY < y + h / 2 { target = i; break }
            y += h + groupGap
        }
        target = max(0, min(target, groups.count - 1))
        guard target != current else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            let g = workingSections[si].groups.remove(at: current)
            workingSections[si].groups.insert(g, at: target)
        }
    }

    // Sub-project headers: reorder nested sub-project groups within their parent group.

    private func subGroupReorderGesture(for subGroup: TabGroup, in parentGroup: TabGroup) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(groupRailSpace))
            .onChanged { value in
                if draggingGroupID == nil && draggingSubGroupID == nil && draggingGroupTabID == nil {
                    guard let parent = sections.flatMap(\.groups).first(where: { $0.id == parentGroup.id }),
                          parent.subGroups.count > 1 else { return }
                    workingSections = sections
                    draggingSubGroupID = subGroup.id
                    dragStartSubGroupY = subGroupTopByID[subGroup.id] ?? groupTopPadding
                }
                guard draggingSubGroupID == subGroup.id else { return }
                groupDragTranslation = value.translation.height
                updateSubGroupOrder(cursorY: value.location.y)
            }
            .onEnded { _ in
                if draggingSubGroupID != nil {
                    model.applyOrder(flattenedIDs())
                }
                resetGroupedDrag()
            }
    }

    private func updateSubGroupOrder(cursorY: CGFloat) {
        guard let id = draggingSubGroupID else { return }
        var found: (si: Int, gi: Int, sgi: Int)?
        outer: for (si, section) in workingSections.enumerated() {
            for (gi, group) in section.groups.enumerated() {
                if let sgi = group.subGroups.firstIndex(where: { $0.id == id }) {
                    found = (si, gi, sgi)
                    break outer
                }
            }
        }
        guard let (si, gi, current) = found else { return }
        let parent = workingSections[si].groups[gi]
        let subGroups = parent.subGroups
        let parentTop = groupTopByID[parent.id] ?? groupTopPadding
        var y = parentTop + groupHeaderHeight
        if !parent.tabs.isEmpty {
            y += groupHeaderGap + rowsHeight(count: parent.tabs.count) + subGroupGap
        } else {
            y += groupHeaderGap
        }

        var target = subGroups.count - 1
        for i in 0..<subGroups.count {
            let h = subBlockHeight(subGroups[i])
            if cursorY < y + h / 2 { target = i; break }
            y += h + subGroupGap
        }
        target = max(0, min(target, subGroups.count - 1))
        guard target != current else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            let moved = workingSections[si].groups[gi].subGroups.remove(at: current)
            workingSections[si].groups[gi].subGroups.insert(moved, at: target)
        }
    }

    // Tab rows: reorder a tab within its own group or nested sub-project group.

    private func tabReorderGesture(
        for tab: WindowTabsModel.Tab,
        parentGroupID: String,
        subGroupID: String?
    ) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(groupRailSpace))
            .onChanged { value in
                if draggingGroupTabID == nil && draggingGroupID == nil && draggingSubGroupID == nil {
                    guard let parent = sections.flatMap(\.groups).first(where: { $0.id == parentGroupID }) else { return }
                    let owningTabs: [WindowTabsModel.Tab]
                    if let subGroupID {
                        guard let sub = parent.subGroups.first(where: { $0.id == subGroupID }) else { return }
                        owningTabs = sub.tabs
                    } else {
                        owningTabs = parent.tabs
                    }
                    guard owningTabs.count > 1,
                          let ti = owningTabs.firstIndex(where: { $0.id == tab.id })
                    else { return }
                    workingSections = sections
                    draggingGroupTabID = tab.id
                    dragStartTabIndex = ti
                }
                guard draggingGroupTabID == tab.id else { return }
                groupDragTranslation = value.translation.height
                updateTabOrder(cursorY: value.location.y)
            }
            .onEnded { _ in
                if draggingGroupTabID != nil {
                    model.applyOrder(flattenedIDs())
                }
                resetGroupedDrag()
            }
    }

    private func updateTabOrder(cursorY: CGFloat) {
        guard let id = draggingGroupTabID else { return }
        // Locate the dragged tab's section, parent group, and optional sub-group.
        var found: (si: Int, gi: Int, sgi: Int?)?
        outer: for (si, section) in workingSections.enumerated() {
            for (gi, group) in section.groups.enumerated() {
                if group.tabs.contains(where: { $0.id == id }) {
                    found = (si, gi, nil)
                    break outer
                }
                if let sgi = group.subGroups.firstIndex(where: { $0.tabs.contains { $0.id == id } }) {
                    found = (si, gi, sgi)
                    break outer
                }
            }
        }
        guard let (si, gi, sgi) = found else { return }

        if let sgi {
            let subGroup = workingSections[si].groups[gi].subGroups[sgi]
            guard let current = subGroup.tabs.firstIndex(where: { $0.id == id }) else { return }
            let top = subGroupTopByID[subGroup.id] ?? groupTopPadding
            let tabsTop = top + subGroupHeaderHeight + groupHeaderGap
            let count = subGroup.tabs.count
            var target = count - 1
            for t in 0..<count {
                let center = tabsTop + CGFloat(t) * rowStep + rowHeight / 2
                if cursorY < center { target = t; break }
            }
            target = max(0, min(target, count - 1))
            guard target != current else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                var tabs = workingSections[si].groups[gi].subGroups[sgi].tabs
                let moved = tabs.remove(at: current)
                tabs.insert(moved, at: target)
                workingSections[si].groups[gi].subGroups[sgi].tabs = tabs
            }
        } else {
            let group = workingSections[si].groups[gi]
            guard let current = group.tabs.firstIndex(where: { $0.id == id }) else { return }
            let top = groupTopByID[group.id] ?? groupTopPadding
            let tabsTop = top + groupHeaderHeight + groupHeaderGap
            let count = group.tabs.count
            var target = count - 1
            for t in 0..<count {
                let center = tabsTop + CGFloat(t) * rowStep + rowHeight / 2
                if cursorY < center { target = t; break }
            }
            target = max(0, min(target, count - 1))
            guard target != current else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                var tabs = workingSections[si].groups[gi].tabs
                let moved = tabs.remove(at: current)
                tabs.insert(moved, at: target)
                workingSections[si].groups[gi].tabs = tabs
            }
        }
    }

    /// Flatten the working sections into a single window order (local section
    /// first, then remote hosts) for the model to apply to the native group.
    private func flattenedIDs() -> [WindowTabsModel.Tab.ID] {
        workingSections.flatMap { $0.groups.flatMap { $0.allTabs.map(\.id) } }
    }

    private func resetGroupedDrag() {
        draggingGroupID = nil
        draggingSubGroupID = nil
        draggingGroupTabID = nil
        workingSections = []
        groupDragTranslation = 0
    }

    private var reclaimedTabsStatusBar: some View {
        let hibernated = model.hibernatedTabCount

        return HStack(spacing: 8) {
            HStack(spacing: 3) {
                Image(systemName: "moon.zzz.fill")
                    .font(.system(size: 9.5, weight: .medium))
                Text("\(hibernated)")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
            }
            .foregroundStyle(Color.indigo)
            .help(String(localized: "Idle Agent tabs sleeping with resources reclaimed"))
            .accessibilityLabel(String(localized: "Sleeping Agent tabs"))
            .accessibilityValue("\(hibernated)")

            Spacer(minLength: 4)

            Button {
                model.wakeHibernatedTabsInGroup()
            } label: {
                Text(String(localized: "Wake All"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.indigo)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.indigo.opacity(0.12), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Wake all sleeping Agent tabs in this window"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private var newTabButton: some View {
        Button {
            railStore.exitAdeckDaemonView(for: model.anchorWindow)
            model.newTab()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                Text("New Tab")
                    .font(.system(size: 12))
                Spacer(minLength: 0)
                if commandKeyMonitor.isCommandHeld && isTabGroupKey,
                   let shortcut = ShortcutTooltipFormatter.shortcutDisplay(
                       forGhosttyAction: "new_tab",
                       fallback: "⌘T",
                       config: ghostty?.config
                   ) {
                    CommandShortcutKeycapBadge(shortcut: shortcut, style: .inline, compact: true)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(TabRailStyle.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(TabRailStyle.hairline, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
    }
}

extension VerticalTabRail {
    // MARK: Host sectioning & title helpers

    private static var hostnameCache: (names: Set<String>, expires: ContinuousClock.Instant)?

    /// SystemConfiguration reads can block on preferences IPC. Share a bounded
    /// cache across all rails and ordering helpers instead of querying per tab
    /// during every SwiftUI update. Hostname changes appear on the next update
    /// after the cache expires, without adding a polling timer.
    static var localHostnames: Set<String> {
        let now = ContinuousClock.now
        if let cached = hostnameCache, now < cached.expires { return cached.names }
        var candidates: [String] = []
        if let name = SCDynamicStoreCopyLocalHostName(nil) as String? {
            candidates.append(name)
        }
        var buffer = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN))
        if gethostname(&buffer, buffer.count) == 0 {
            candidates.append(String(cString: buffer))
        }
        let names = localHostnames(from: candidates)
        hostnameCache = (names, now.advanced(by: .seconds(60)))
        return names
    }

    static func localHostnames(from candidates: [String]) -> Set<String> {
        var names: Set<String> = ["localhost", "127.0.0.1", "::1"]
        for candidate in candidates {
            let full = normalizedHostname(candidate)
            guard !full.isEmpty else { continue }
            names.insert(full)
            if let dot = full.firstIndex(of: ".") {
                names.insert(String(full[..<dot]))
            } else {
                names.insert(full + ".local")
            }
        }
        return names
    }

    private static func normalizedHostname(_ hostname: String) -> String {
        var result = hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while result.hasSuffix(".") { result.removeLast() }
        return result
    }

    /// Same as the instance `remoteHost(_:)` but usable from static context
    /// (the visual ordering helper below runs off the model, without a live
    /// SwiftUI view).
    static func remoteHost(for tab: WindowTabsModel.Tab) -> String? {
        remoteHost(for: tab, localHostnames: localHostnames)
    }

    static func remoteHost(for tab: WindowTabsModel.Tab, localHostnames: Set<String>) -> String? {
        switch tab.sshConnectionState {
        case .remote(let endpoint): return endpoint.groupLabel
        case .local: return nil
        case .unknown: break
        }
        for title in hostTitleCandidates(for: tab) {
            guard let host = TabRow.parseHostTitle(title.strippingBellPrefix).host else { continue }
            return localHostnames.contains(normalizedHostname(host)) ? nil : host
        }
        return nil
    }

    static func hostTitleCandidates(for tab: WindowTabsModel.Tab) -> [String] {
        let focused = tab.surfaceTitles.first(where: \.isFocused) ?? tab.surfaceTitles.first
        return [focused?.title, tab.title].compactMap { $0 }
    }

    static func remoteTitlePath(
        from candidates: [String],
        sshState: SSHConnectionState,
        localHostnames: Set<String>
    ) -> String? {
        for title in candidates {
            let stripped = title.strippingBellPrefix
            guard !isSSHCommandTitle(stripped) else { continue }
            let parsed = TabRow.parseHostTitle(stripped)
            guard let host = parsed.host, parsed.path != stripped else { continue }
            // Ignore a stale local-host prompt title when connected to a remote endpoint,
            // while still accepting remote hostnames that differ from an IP or SSH alias.
            if case .remote(let endpoint) = sshState,
               localHostnames.contains(normalizedHostname(host)),
               !localHostnames.contains(normalizedHostname(endpoint.host)) { continue }
            return normalizeRemoteGroupPath(parsed.path)
        }
        return nil
    }

    private static func isSSHCommandTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("ssh://") { return true }
        let tokens = trimmed.split { $0.isWhitespace }.map(String.init)
        return TabRow.sshArgumentsStartIndex(in: tokens) != nil
    }

    /// Remote directories must come from a remote prompt, never the local SSH client's cwd.
    static func groupPath(for tab: WindowTabsModel.Tab) -> String {
        groupPath(for: tab, localHostnames: localHostnames)
    }

    static func groupPath(for tab: WindowTabsModel.Tab, localHostnames: Set<String>) -> String {
        if remoteHost(for: tab, localHostnames: localHostnames) == nil { return tab.pwd ?? "" }
        if let titlePath = remoteTitlePath(
            from: hostTitleCandidates(for: tab),
            sshState: tab.sshConnectionState,
            localHostnames: localHostnames) {
            return titlePath
        }
        if let promptDirectory = tab.remotePromptDirectory {
            let normalized = normalizeRemoteGroupPath(promptDirectory)
            if !normalized.isEmpty { return normalized }
        }
        return ""
    }

    private static func normalizeRemoteGroupPath(_ path: String) -> String {
        var result = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.count > 1, result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    /// Canonical group ID shared between `buildHostSections` and
    /// `groupedVisualOrder(for:excludingCollapsedGroupIDs:)` so collapse lookup
    /// stays backed by a single source of truth.
    static func groupID(host: String?, path: String) -> String {
        let prefix = host ?? "\u{1}local"
        return "\(prefix)\u{1}\(path.isEmpty ? "\u{1}ungrouped" : path)"
    }

    /// Canonical nested sub-project group ID shared between `buildHostSections`
    /// and `groupedVisualOrder(for:excludingCollapsedGroupIDs:)`.
    static func subGroupID(host: String?, parentPath: String, subPath: String) -> String {
        let prefix = host ?? "\u{1}local"
        return "\(prefix)\u{1}\(parentPath)\u{1}sub\u{1}\(subPath)"
    }

    /// Flatten a list of tabs into the same top-to-bottom order the rail
    /// renders when auto-grouping is enabled: local section first, then remote
    /// hosts in first-appearance order; within each section, tabs are grouped
    /// by working directory (also in first-appearance order). When
    /// `excludingCollapsedGroupIDs` is non-empty, tabs belonging to any
    /// collapsed top-level group (including its nested sub-projects) or
    /// collapsed sub-project group are omitted.
    static func groupedVisualOrder(
        for tabs: [WindowTabsModel.Tab],
        excludingCollapsedGroupIDs collapsedGroupIDs: Set<String> = []
    ) -> [WindowTabsModel.Tab] {
        var localTabs: [WindowTabsModel.Tab] = []
        var remoteOrder: [String] = []
        var remoteTabs: [String: [WindowTabsModel.Tab]] = [:]
        for tab in tabs {
            if let host = remoteHost(for: tab) {
                if remoteTabs[host] == nil {
                    remoteOrder.append(host)
                    remoteTabs[host] = []
                }
                remoteTabs[host]?.append(tab)
            } else {
                localTabs.append(tab)
            }
        }

        func groupByPath(
            _ list: [WindowTabsModel.Tab],
            keys: [String],
            host: String
        ) -> [WindowTabsModel.Tab] {
            var order: [String] = []
            var buckets: [String: [WindowTabsModel.Tab]] = [:]
            for (tab, key) in zip(list, keys) {
                if buckets[key] == nil {
                    order.append(key)
                    buckets[key] = []
                }
                buckets[key]?.append(tab)
            }
            var ordered: [WindowTabsModel.Tab] = []
            for key in order {
                if !collapsedGroupIDs.isEmpty,
                   collapsedGroupIDs.contains(groupID(host: host, path: key)) {
                    continue
                }
                ordered.append(contentsOf: buckets[key] ?? [])
            }
            return ordered
        }

        let localAssignments = WorkspaceSubProjectGrouping.resolveAssignments(
            for: localTabs.map { groupPath(for: $0) }
        )

        var localOrder: [String] = []
        var localDirectBuckets: [String: [WindowTabsModel.Tab]] = [:]
        var localSubOrder: [String: [String]] = [:]
        var localSubBuckets: [String: [String: [WindowTabsModel.Tab]]] = [:]
        for (tab, assignment) in zip(localTabs, localAssignments) {
            let key = assignment.groupPath
            if localDirectBuckets[key] == nil {
                localOrder.append(key)
                localDirectBuckets[key] = []
            }
            if let subProject = assignment.subProject {
                let subKey = subProject.path
                if localSubBuckets[key]?[subKey] == nil {
                    localSubOrder[key, default: []].append(subKey)
                    localSubBuckets[key, default: [:]][subKey] = []
                }
                localSubBuckets[key]?[subKey]?.append(tab)
            } else {
                localDirectBuckets[key]?.append(tab)
            }
        }

        var result: [WindowTabsModel.Tab] = []
        for key in localOrder {
            if !collapsedGroupIDs.isEmpty,
               collapsedGroupIDs.contains(groupID(host: nil, path: key)) {
                continue
            }
            result.append(contentsOf: localDirectBuckets[key] ?? [])
            for subKey in localSubOrder[key] ?? [] {
                if !collapsedGroupIDs.isEmpty,
                   collapsedGroupIDs.contains(subGroupID(host: nil, parentPath: key, subPath: subKey)) {
                    continue
                }
                result.append(contentsOf: localSubBuckets[key]?[subKey] ?? [])
            }
        }
        for host in remoteOrder {
            let hostTabs = remoteTabs[host] ?? []
            result.append(contentsOf: groupByPath(
                hostTabs,
                keys: hostTabs.map { groupPath(for: $0) },
                host: host
            ))
        }
        return result
    }

    /// The text shown for a tab in the rail. Native agent status glyphs stay
    /// visible (hoisting trailing ones like Cursor CLI's `" - ⏳ Working ..."`
    /// to the front so narrow rows don't truncate them); any `user@host:`
    /// prefix moves to the section divider.
    static func displayTitle(_ title: String, agentSessionTitle: String? = nil) -> String {
        let stripped = title.strippingNotificationBellPrefix
        let parsed = TabRow.parseHostTitle(stripped)
        let localTitle = parsed.host != nil ? parsed.path : stripped
        let hoisted = localTitle.hoistingTrailingAgentStatusPrefix
        if let agentTitle = agentSessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !agentTitle.isEmpty {
            let statusPrefix = hoisted.leadingStatusGlyphPrefix
            if !statusPrefix.isEmpty, !agentTitle.hasPrefix(statusPrefix) {
                return "\(statusPrefix)\(agentTitle)"
            }
            return agentTitle
        }
        return hoisted
    }

    /// Returns the synthesized execution status glyph state when the live
    /// foreground agent is active and the terminal's own OSC title does not
    /// already include a native status indicator (such as Claude's `⠂`/`✳`,
    /// Codex's spinner, or Cursor's trailing native status — including
    /// `" - ✅ Ready"`).
    static func synthesizedExecutionStatus(
        for title: String,
        agentExecutionStatus: AgentTabExecutionStatus?
    ) -> AgentTabExecutionStatus? {
        guard let agentExecutionStatus else { return nil }
        let stripped = title.strippingNotificationBellPrefix
        let parsed = TabRow.parseHostTitle(stripped)
        let localTitle = parsed.host != nil ? parsed.path : stripped
        guard !localTitle.hasTrailingNativeAgentStatus else { return nil }
        let hoisted = localTitle.hoistingTrailingAgentStatusPrefix
        guard hoisted.leadingStatusGlyphPrefix.isEmpty else { return nil }
        return agentExecutionStatus
    }

    /// Reuse the rail's displayed name while keeping remote-host context intact,
    /// preferring an active agent's latest user prompt when present.
    static func titlebarTitle(
        workingDirectory: String?,
        title: String,
        userPrompt: String? = nil,
        titleOverride: String? = nil,
        renamedTitle: String? = nil,
        renameSupersedesPrompt: Bool = false,
        agentExecutionStatus: AgentTabExecutionStatus? = nil,
        statusFrameIndex: Int = 0
    ) -> String {
        let stripped = title.strippingNotificationBellPrefix
        let effectiveExecutionStatus = synthesizedExecutionStatus(
            for: title,
            agentExecutionStatus: agentExecutionStatus
        )
        if TabRow.parseHostTitle(stripped).host != nil {
            if let promptSegment = TerminalWindowTitleFormatter.formatPromptSegment(
                tabTitle: stripped,
                userPrompt: userPrompt,
                titleOverride: titleOverride,
                renamedTitle: renamedTitle,
                renameSupersedesPrompt: renameSupersedesPrompt,
                agentExecutionStatus: effectiveExecutionStatus,
                statusFrameIndex: statusFrameIndex
            ) {
                return "\(stripped) -> \(promptSegment)"
            }
            if stripped.leadingStatusGlyphPrefix.isEmpty {
                let synthesizedPrefix = AgentExecutionStatusGlyph.prefix(
                    for: effectiveExecutionStatus,
                    frameIndex: statusFrameIndex
                )
                if !synthesizedPrefix.isEmpty {
                    return "\(synthesizedPrefix)\(stripped)"
                }
            }
            return stripped
        }
        let displayed = displayTitle(title)
        return TerminalWindowTitleFormatter.format(
            workingDirectory: workingDirectory,
            tabTitle: displayed,
            comparisonTitle: displayed.strippingBellPrefix,
            userPrompt: userPrompt,
            titleOverride: titleOverride,
            renamedTitle: renamedTitle,
            renameSupersedesPrompt: renameSupersedesPrompt,
            agentExecutionStatus: effectiveExecutionStatus,
            statusFrameIndex: statusFrameIndex)
    }

    fileprivate static func localGitPath(for path: String, host: String?) -> String? {
        guard host == nil, path.hasPrefix("/") else { return nil }
        return path
    }

    /// The directory's short, human-friendly name shown on the group's frame:
    /// the home directory as `~`, otherwise the last path component.
    static func groupLabel(for path: String) -> String {
        guard !path.isEmpty else { return "Shell" }
        let abbreviated = path.abbreviatedPath
        if abbreviated == "~" { return "~" }
        let last = (path as NSString).lastPathComponent
        return (last.isEmpty || last == "/") ? abbreviated : last
    }

    /// A stable, pleasant, theme-adaptive `NSColor` for a visible directory group.
    /// We still seed from the directory path (and host) so colors remain
    /// deterministic across rebuilds, allocate from a broad shuffled palette,
    /// linearly probe away from slots already used in the current rail, and
    /// calibrate luminance per appearance so both Dark and Light themes remain
    /// crisp and legible.
    static func groupNSColor(for path: String, host: String?, usedSlots: inout Set<Int>) -> NSColor {
        let seed = [host ?? "local", path.isEmpty ? "shell" : path].joined(separator: "\u{1}")
        let preferred = Int(stableHash(seed) % UInt64(groupColorPalette.count))
        let slot: Int
        if usedSlots.count < groupColorPalette.count {
            slot = (0..<groupColorPalette.count)
                .map { (preferred + $0) % groupColorPalette.count }
                .first { !usedSlots.contains($0) } ?? preferred
        } else {
            slot = preferred
        }
        usedSlots.insert(slot)
        return adaptiveGroupNSColors[slot]
    }

    static func groupColor(for path: String, host: String?, usedSlots: inout Set<Int>) -> Color {
        Color(nsColor: groupNSColor(for: path, host: host, usedSlots: &usedSlots))
    }

    /// Palette deliberately jumps around the color wheel instead of walking it
    /// linearly, so nearby groups are visually distinct even when hashes land in
    /// adjacent slots. 48 slots is enough to keep normal tab rails unique.
    static let groupColorPalette: [Double] = [
        0.02, 0.58, 0.31, 0.78, 0.14, 0.67, 0.42, 0.91,
        0.24, 0.72, 0.06, 0.50, 0.36, 0.84, 0.18, 0.63,
        0.46, 0.96, 0.28, 0.75, 0.10, 0.55, 0.39, 0.88,
        0.21, 0.69, 0.03, 0.52, 0.34, 0.81, 0.16, 0.60,
        0.44, 0.93, 0.26, 0.73, 0.08, 0.57, 0.37, 0.86,
        0.19, 0.65, 0.48, 0.98, 0.30, 0.70, 0.12, 0.54,
    ]

    /// Pre-calibrated dynamic `NSColor` table matching `groupColorPalette` 1:1
    /// so rail rebuilds and draw passes stay O(1) with zero per-frame math.
    private static let adaptiveGroupNSColors: [NSColor] = groupColorPalette.map {
        TabRailAdaptiveColor.groupNSColor(hue: $0)
    }

    private static func stableHash(_ value: String) -> UInt64 {
        var hash: UInt64 = 5381
        for byte in value.utf8 {
            hash = (hash &* 33) &+ UInt64(byte)
        }
        return hash
    }
    /// Shared section/group builder used by both the pure AppKit `VerticalTabRailAppKitView`
    /// and legacy SwiftUI rail surfaces so directory/sub-project grouping and color assignment
    /// stay backed by a single source of truth.
    @MainActor
    static func buildHostSections(
        from tabs: [WindowTabsModel.Tab],
        groupCustomizations: TabGroupCustomizationStore = .shared
    ) -> [HostSection] {
        var localTabs: [WindowTabsModel.Tab] = []
        var remoteOrder: [String] = []
        var remoteTabs: [String: [WindowTabsModel.Tab]] = [:]
        for tab in tabs {
            if let host = VerticalTabRail.remoteHost(for: tab) {
                if remoteTabs[host] == nil {
                    remoteOrder.append(host)
                    remoteTabs[host] = []
                }
                remoteTabs[host]?.append(tab)
            } else {
                localTabs.append(tab)
            }
        }

        func buildGroups(
            _ sectionTabs: [WindowTabsModel.Tab],
            host: String?,
            usedColorSlots: inout Set<Int>
        ) -> [TabGroup] {
            let assignments: [WorkspaceGroupAssignment]
            if host == nil {
                assignments = WorkspaceSubProjectGrouping.resolveAssignments(
                    for: sectionTabs.map { VerticalTabRail.groupPath(for: $0) }
                )
            } else {
                assignments = sectionTabs.map {
                    WorkspaceGroupAssignment(groupPath: VerticalTabRail.groupPath(for: $0), subProject: nil)
                }
            }

            var order: [String] = []
            var directBuckets: [String: [WindowTabsModel.Tab]] = [:]
            var subOrderByGroup: [String: [String]] = [:]
            var subProjectByPath: [String: [String: WorkspaceProject]] = [:]
            var subBucketsByGroup: [String: [String: [WindowTabsModel.Tab]]] = [:]

            for (tab, assignment) in zip(sectionTabs, assignments) {
                let key = assignment.groupPath
                if directBuckets[key] == nil {
                    order.append(key)
                    directBuckets[key] = []
                }
                if let subProject = assignment.subProject {
                    let subKey = subProject.path
                    if subBucketsByGroup[key]?[subKey] == nil {
                        subOrderByGroup[key, default: []].append(subKey)
                        subProjectByPath[key, default: [:]][subKey] = subProject
                        subBucketsByGroup[key, default: [:]][subKey] = []
                    }
                    subBucketsByGroup[key]?[subKey]?.append(tab)
                } else {
                    directBuckets[key]?.append(tab)
                }
            }

            let prefix = host ?? "\u{1}local"
            var groups: [TabGroup] = []
            for key in order {
                let persistenceKey = TabGroupCustomizationStore.key(path: key, host: host)
                let customColor = groupCustomizations.color(for: persistenceKey)
                let nsColor: NSColor
                if let picked = customColor.adaptiveGroupColor {
                    nsColor = picked
                } else {
                    nsColor = VerticalTabRail.groupNSColor(for: key, host: host, usedSlots: &usedColorSlots)
                }

                var subGroups: [TabGroup] = []
                for subKey in subOrderByGroup[key] ?? [] {
                    guard let subProject = subProjectByPath[key]?[subKey],
                          let subTabs = subBucketsByGroup[key]?[subKey],
                          !subTabs.isEmpty else { continue }
                    let subPersistenceKey = TabGroupCustomizationStore.key(path: subKey, host: host)
                    let subCustomColor = groupCustomizations.color(for: subPersistenceKey)
                    let subNSColor: NSColor
                    if let picked = subCustomColor.adaptiveGroupColor {
                        subNSColor = picked
                    } else {
                        subNSColor = VerticalTabRail.groupNSColor(for: subKey, host: host, usedSlots: &usedColorSlots)
                    }
                    subGroups.append(TabGroup(
                        id: VerticalTabRail.subGroupID(host: host, parentPath: key, subPath: subKey),
                        persistenceKey: subPersistenceKey,
                        label: groupCustomizations.name(for: subPersistenceKey) ?? subProject.name,
                        fullPath: subProject.displayPath,
                        gitPath: VerticalTabRail.localGitPath(for: subKey, host: host),
                        nsColor: subNSColor,
                        customColor: subCustomColor,
                        tabs: subTabs,
                        subGroups: [],
                        parentWorkspacePath: VerticalTabRail.localGitPath(for: key, host: host)
                    ))
                }

                groups.append(TabGroup(
                    id: VerticalTabRail.groupID(host: host, path: key),
                    persistenceKey: persistenceKey,
                    label: groupCustomizations.name(for: persistenceKey) ?? VerticalTabRail.groupLabel(for: key),
                    fullPath: key.isEmpty ? "" : key.abbreviatedPath,
                    gitPath: VerticalTabRail.localGitPath(for: key, host: host),
                    nsColor: nsColor,
                    customColor: customColor,
                    tabs: directBuckets[key] ?? [],
                    subGroups: subGroups
                ))
            }
            return groups
        }

        var result: [HostSection] = []
        var usedColorSlots: Set<Int> = []
        if !localTabs.isEmpty {
            result.append(HostSection(
                id: "\u{1}local",
                host: nil,
                groups: buildGroups(localTabs, host: nil, usedColorSlots: &usedColorSlots)
            ))
        }
        for host in remoteOrder {
            result.append(HostSection(
                id: host,
                host: host,
                groups: buildGroups(remoteTabs[host] ?? [], host: host, usedColorSlots: &usedColorSlots)
            ))
        }
        return result
    }
}

/// A run of tabs that share a working directory, rendered as one colored
/// frame in the rail. A parent workspace group may also contain nested
/// `subGroups` for configured Sub Projects.
struct TabGroup: Identifiable {
    /// Stable identity for `ForEach` (the directory path, or a sentinel for
    /// the "no pwd yet" bucket).
    let id: String
    /// Key this group's persisted name and color are stored under. Nil for the
    /// "no pwd yet" bucket, which has no directory to remember it by.
    let persistenceKey: String?
    /// Short name shown on the frame: the user's own name for the directory,
    /// falling back to its last path component.
    let label: String
    /// Home-abbreviated full path, shown as the header's tooltip.
    let fullPath: String
    /// Local filesystem path used to resolve the Git branch. Nil for remote or
    /// non-file-system groups.
    let gitPath: String?
    /// Appearance-aware dynamic `NSColor` used for this directory's frame,
    /// bar, branch pill, and label in both AppKit and SwiftUI rail views.
    let nsColor: NSColor
    /// SwiftUI `Color` view over `nsColor`.
    var color: Color { Color(nsColor: nsColor) }
    /// The user's explicit color choice, or `.none` when `color` was assigned
    /// automatically. Drives the selection shown in the group's color palette.
    let customColor: TerminalTabColor
    /// Direct tabs belonging to this group itself.
    var tabs: [WindowTabsModel.Tab]
    /// Nested sub-project groups wrapped inside this parent group.
    var subGroups: [TabGroup] = []
    /// Local parent workspace path when this group represents a configured Sub Project.
    var parentWorkspacePath: String? = nil

    /// All tabs under this group in top-to-bottom visual order.
    var allTabs: [WindowTabsModel.Tab] {
        tabs + subGroups.flatMap(\.allTabs)
    }
}

/// Tracks whether the Command key is currently held and which window or native
/// tab group currently owns key focus, so main-window controls and the floating
/// shortcut bar can reveal keyboard shortcut hints without flickering across
/// intra-group tab switches.
@MainActor
final class CommandKeyMonitor: ObservableObject {
    static let shared = CommandKeyMonitor()
    static let defaultHintBarDelay: TimeInterval = 0.14

    /// Identifies the active key scope without retaining any `NSWindow` or
    /// `NSWindowTabGroup`. Two tabs in the same `NSWindowTabGroup` share the
    /// exact same `.tabGroup` scope, so switching between them does not churn
    /// published key-window state.
    enum ActiveKeyScope: Equatable {
        case none
        case tabGroup(ObjectIdentifier)
        case window(ObjectIdentifier)
    }

    @Published private(set) var isCommandHeld = false
    /// Becomes `true` once Command has been held past `hintBarDelay` without an
    /// intervening chord key press, preventing quick `⌘C`/`⌘V` strokes from
    /// flashing the bottom floating shortcut bar.
    @Published private(set) var isCommandHintBarVisible = false
    @Published private(set) var activeKeyScope: ActiveKeyScope = .none

    private let hintBarDelay: TimeInterval
    private var activeLeaseCount = 0
    private var monitor: Any?
    private var keyDownMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var keyWindowObservers: [NSObjectProtocol] = []
    private var resignKeyReconcileWorkItem: DispatchWorkItem?
    private var hintBarShowWorkItem: DispatchWorkItem?

    init(hintBarDelay: TimeInterval = CommandKeyMonitor.defaultHintBarDelay) {
        self.hintBarDelay = max(0, hintBarDelay)
    }

    static func keyScope(for window: NSWindow?) -> ActiveKeyScope {
        guard let window else { return .none }
        if let group = window.tabGroup {
            return .tabGroup(ObjectIdentifier(group))
        }
        return .window(ObjectIdentifier(window))
    }

    func isActive(
        for window: NSWindow?,
        isCommandHeldOverride: Bool? = nil,
        activeKeyScopeOverride: ActiveKeyScope? = nil
    ) -> Bool {
        let held = isCommandHeldOverride ?? isCommandHeld
        guard held, let window else { return false }
        let scope = activeKeyScopeOverride ?? activeKeyScope
        return scope == Self.keyScope(for: window)
    }

    func isHintBarActive(
        for window: NSWindow?,
        isHintBarVisibleOverride: Bool? = nil,
        activeKeyScopeOverride: ActiveKeyScope? = nil
    ) -> Bool {
        let visible = isHintBarVisibleOverride ?? isCommandHintBarVisible
        guard visible, let window else { return false }
        let scope = activeKeyScopeOverride ?? activeKeyScope
        return scope == Self.keyScope(for: window)
    }

    /// Acquires a shared lease on the monitor, starting it on the first active
    /// consumer so switching tabs never tears down or resets `isCommandHeld`.
    func acquire() {
        activeLeaseCount += 1
        if activeLeaseCount == 1 {
            start()
        }
    }

    /// Releases a shared lease acquired via `acquire()`, stopping the underlying
    /// event monitor once the last consumer disappears.
    func release() {
        guard activeLeaseCount > 0 else { return }
        activeLeaseCount -= 1
        if activeLeaseCount == 0 {
            stop()
        }
    }

    func start() {
        guard monitor == nil else { return }
        refreshFromSystem()
        // A local monitor is enough: the hints only matter while the app is
        // active, and `.flagsChanged` fires on every modifier transition.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let held = event.modifierFlags.contains(.command)
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.updateCommandHeld(held) }
            } else {
                Task { @MainActor [weak self] in self?.updateCommandHeld(held) }
            }
            return event
        }
        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.modifierFlags.contains(.command) {
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.handleKeyDownWhileCommandHeld() }
                } else {
                    Task { @MainActor [weak self] in self?.handleKeyDownWhileCommandHeld() }
                }
            }
            return event
        }

        // If the app deactivates while ⌘ is down (e.g. ⌘-Tab away), the key-up
        // `flagsChanged` never reaches this local monitor, so clear the state
        // on resign to avoid a hint that stays stuck on.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleApplicationResignActive() }
            } else {
                Task { @MainActor [weak self] in self?.handleApplicationResignActive() }
            }
        }
        let center = NotificationCenter.default
        let becomeKeyObserver = center.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let window = note.object as? NSWindow
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleWindowDidBecomeKey(window) }
            } else {
                Task { @MainActor [weak self] in self?.handleWindowDidBecomeKey(window) }
            }
        }
        // Defer key-resign reconciliation to the next main-loop turn so an
        // intra-group tab switch (`windowA.resignKey` -> `windowB.becomeKey`)
        // never briefly drops `activeKeyScope` to `.none`.
        let resignKeyObserver = center.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.scheduleKeyWindowReconcile() }
            } else {
                Task { @MainActor [weak self] in self?.scheduleKeyWindowReconcile() }
            }
        }
        keyWindowObservers = [becomeKeyObserver, resignKeyObserver]
    }

    func stop() {
        resignKeyReconcileWorkItem?.cancel()
        resignKeyReconcileWorkItem = nil
        hintBarShowWorkItem?.cancel()
        hintBarShowWorkItem = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let keyDownMonitor { NSEvent.removeMonitor(keyDownMonitor) }
        keyDownMonitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        for observer in keyWindowObservers { NotificationCenter.default.removeObserver(observer) }
        keyWindowObservers = []
        updateCommandHeld(false)
        updateActiveKeyScope(.none)
    }

    var isRunning: Bool { monitor != nil }

    func handleKeyDownWhileCommandHeld() {
        // Cancel a still-pending bar reveal so quick chords like ⌘C/⌘V never
        // flash the floating bar, while keeping an already-visible bar open so
        // users can hold ⌘ and step through ⌘[/⌘] or ⇧⌘E continuously.
        if !isCommandHintBarVisible {
            hintBarShowWorkItem?.cancel()
            hintBarShowWorkItem = nil
        }
    }

    func handleWindowDidBecomeKey(_ window: NSWindow?, commandHeldOverride: Bool? = nil) {
        resignKeyReconcileWorkItem?.cancel()
        resignKeyReconcileWorkItem = nil
        updateCommandHeld(commandHeldOverride ?? NSEvent.modifierFlags.contains(.command))
        updateActiveKeyScope(Self.keyScope(for: window ?? NSApp.keyWindow))
    }

    func scheduleKeyWindowReconcile(
        keyWindowProvider: @escaping @MainActor () -> NSWindow? = { NSApp.keyWindow },
        commandHeldProvider: @escaping @MainActor () -> Bool = { NSEvent.modifierFlags.contains(.command) }
    ) {
        resignKeyReconcileWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.resignKeyReconcileWorkItem = nil
                self.updateCommandHeld(commandHeldProvider())
                self.updateActiveKeyScope(Self.keyScope(for: keyWindowProvider()))
            }
        }
        resignKeyReconcileWorkItem = work
        DispatchQueue.main.async(execute: work)
    }

    func handleApplicationResignActive() {
        resignKeyReconcileWorkItem?.cancel()
        resignKeyReconcileWorkItem = nil
        updateCommandHeld(false)
        updateActiveKeyScope(.none)
    }

    func updateCommandHeld(_ held: Bool) {
        guard held != isCommandHeld else { return }
        isCommandHeld = held
        hintBarShowWorkItem?.cancel()
        hintBarShowWorkItem = nil
        if held {
            if hintBarDelay <= 0 {
                if !isCommandHintBarVisible {
                    isCommandHintBarVisible = true
                }
            } else {
                let work = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.isCommandHeld else { return }
                        self.hintBarShowWorkItem = nil
                        if !self.isCommandHintBarVisible {
                            self.isCommandHintBarVisible = true
                        }
                    }
                }
                hintBarShowWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + hintBarDelay, execute: work)
            }
        } else if isCommandHintBarVisible {
            isCommandHintBarVisible = false
        }
    }

    private func updateActiveKeyScope(_ scope: ActiveKeyScope) {
        guard scope != activeKeyScope else { return }
        activeKeyScope = scope
    }

    private func refreshFromSystem() {
        updateCommandHeld(NSEvent.modifierFlags.contains(.command))
        updateActiveKeyScope(Self.keyScope(for: NSApp.keyWindow))
    }

    deinit {
        resignKeyReconcileWorkItem?.cancel()
        hintBarShowWorkItem?.cancel()
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let keyDownMonitor { NSEvent.removeMonitor(keyDownMonitor) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        for observer in keyWindowObservers { NotificationCenter.default.removeObserver(observer) }
    }
}

/// Shared, subscriber-scoped Git branch observer for all vertical tab rails.
///
/// Keeping one shared cache with a short cleanup grace period avoids clearing
/// branch badges or closing/reopening `.git/HEAD` file descriptors during brief
/// visibility handoffs when switching tabs within the same project, while still
/// reclaiming unused watchers and cache entries once no rail references a path.
@MainActor
final class GitBranchObserver: ObservableObject {
    static let shared = GitBranchObserver()

    @Published private(set) var branchesByPath: [String: String] = [:]

    private var pathsBySubscriber: [UUID: Set<String>] = [:]
    private var watchedPaths: Set<String> = []
    private var watchers: [String: HeadWatcher] = [:]
    private var inFlightPaths: Set<String> = []
    private var pendingCleanupItems: [String: DispatchWorkItem] = [:]
    private let cleanupGraceInterval: TimeInterval
    private let branchInfoProvider: @Sendable (URL) -> GitBranchResolver.BranchInfo

    init(
        cleanupGraceInterval: TimeInterval = 2.0,
        branchInfoProvider: @escaping @Sendable (URL) -> GitBranchResolver.BranchInfo = GitBranchResolver.branchInfo(in:)
    ) {
        self.cleanupGraceInterval = cleanupGraceInterval
        self.branchInfoProvider = branchInfoProvider
    }

    deinit {
        for work in pendingCleanupItems.values { work.cancel() }
        for watcher in watchers.values { watcher.cancel() }
    }

    func setPaths(_ paths: [String], for subscriberID: UUID) {
        if paths.isEmpty {
            pathsBySubscriber.removeValue(forKey: subscriberID)
        } else {
            pathsBySubscriber[subscriberID] = Set(paths)
        }
        reconcileWatchedPaths()
    }

    func removeSubscriber(_ subscriberID: UUID) {
        guard pathsBySubscriber.removeValue(forKey: subscriberID) != nil else { return }
        reconcileWatchedPaths()
    }

    private func isPathActive(_ path: String) -> Bool {
        pathsBySubscriber.values.contains { $0.contains(path) }
    }

    private func reconcileWatchedPaths() {
        var desired = Set<String>()
        for set in pathsBySubscriber.values {
            desired.formUnion(set)
        }

        for path in desired {
            pendingCleanupItems.removeValue(forKey: path)?.cancel()
            if watchedPaths.insert(path).inserted {
                reload(path: path, replaceWatcher: false)
            }
        }

        for inactive in watchedPaths.subtracting(desired) {
            scheduleCleanup(for: inactive)
        }
    }

    private func scheduleCleanup(for path: String) {
        guard pendingCleanupItems[path] == nil else { return }
        if cleanupGraceInterval <= 0 {
            evict(path: path)
            return
        }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingCleanupItems.removeValue(forKey: path)
                guard !self.isPathActive(path) else { return }
                self.evict(path: path)
            }
        }
        pendingCleanupItems[path] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + cleanupGraceInterval, execute: work)
    }

    private func evict(path: String) {
        watchedPaths.remove(path)
        watchers.removeValue(forKey: path)?.cancel()
        branchesByPath.removeValue(forKey: path)
    }

    func refreshNow() {
        for path in watchedPaths where isPathActive(path) {
            reload(path: path, replaceWatcher: false)
        }
    }

    func refreshPath(_ path: String) {
        if watchedPaths.contains(path), isPathActive(path) {
            reload(path: path, replaceWatcher: false)
            return
        }
        // Match a watched repo root containing this subdirectory.
        for watched in watchedPaths where isPathActive(watched)
            && (path == watched || path.hasPrefix(watched + "/")) {
            reload(path: watched, replaceWatcher: false)
        }
    }

    private func reload(path: String, replaceWatcher: Bool) {
        guard inFlightPaths.insert(path).inserted else { return }
        let provider = branchInfoProvider
        Task.detached(priority: .utility) {
            let info = provider(URL(fileURLWithPath: path))
            await MainActor.run {
                self.inFlightPaths.remove(path)
                guard self.watchedPaths.contains(path) else { return }

                if let branch = info.branch {
                    if self.branchesByPath[path] != branch {
                        self.branchesByPath[path] = branch
                    }
                } else if self.branchesByPath[path] != nil {
                    self.branchesByPath.removeValue(forKey: path)
                }

                self.watch(path: path, headPath: info.headPath, replace: replaceWatcher)
            }
        }
    }

    private func watch(path: String, headPath: String?, replace: Bool) {
        if let existing = watchers[path], !replace, existing.headPath == headPath { return }

        watchers.removeValue(forKey: path)?.cancel()
        guard let headPath else { return }

        let fd = open(headPath, O_EVTONLY)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.attrib, .delete, .extend, .rename, .write],
            queue: DispatchQueue.global(qos: .utility))

        let watcher = HeadWatcher(headPath: headPath, source: source)
        source.setEventHandler { [weak self] in
            DispatchQueue.main.async {
                self?.reload(path: path, replaceWatcher: true)
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        watchers[path] = watcher
        source.resume()
    }

    private final class HeadWatcher {
        let headPath: String
        private let source: DispatchSourceFileSystemObject
        private var didCancel = false

        init(headPath: String, source: DispatchSourceFileSystemObject) {
            self.headPath = headPath
            self.source = source
        }

        deinit {
            cancel()
        }

        func cancel() {
            guard !didCancel else { return }
            didCancel = true
            source.cancel()
        }
    }
}

enum GitBranchResolver {
    struct BranchInfo {
        let branch: String?
        let headPath: String?
    }

    static func branchInfo(in url: URL) -> BranchInfo {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        // Fast path: walk up to locate `.git/HEAD` directly in Swift without
        // spawning two `git` subprocesses on every directory change.
        if let fast = fastBranchInfo(startingAt: url.standardizedFileURL) {
            return fast
        }
        let branch = currentBranch(in: url)
        let headPath = resolvedGitPath(named: "HEAD", in: path)
        return BranchInfo(branch: branch, headPath: headPath)
    }

    private static func fastBranchInfo(startingAt startURL: URL) -> BranchInfo? {
        let fm = FileManager.default
        var current = startURL
        for _ in 0..<24 {
            let dotGit = current.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit.path, isDirectory: &isDir) {
                let gitDirPath: String
                if isDir.boolValue {
                    gitDirPath = dotGit.path
                } else if let content = try? String(contentsOf: dotGit, encoding: .utf8),
                          content.hasPrefix("gitdir:") {
                    let raw = content
                        .dropFirst("gitdir:".count)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let resolved = raw.hasPrefix("/")
                        ? URL(fileURLWithPath: raw)
                        : URL(fileURLWithPath: raw, relativeTo: current)
                    gitDirPath = resolved.standardizedFileURL.path(percentEncoded: false)
                } else {
                    return nil
                }

                let headPath = (gitDirPath as NSString).appendingPathComponent("HEAD")
                guard let headRaw = try? String(contentsOfFile: headPath, encoding: .utf8) else {
                    return nil
                }
                let trimmed = headRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("ref: refs/heads/") {
                    let branch = String(trimmed.dropFirst("ref: refs/heads/".count))
                    return BranchInfo(branch: branch.isEmpty ? nil : branch, headPath: headPath)
                }
                if trimmed.hasPrefix("ref: ") {
                    let ref = String(trimmed.dropFirst("ref: ".count))
                    let shortRef = ref.split(separator: "/").last.map(String.init) ?? ref
                    return BranchInfo(branch: shortRef.isEmpty ? nil : shortRef, headPath: headPath)
                }
                if trimmed.count >= 7 {
                    return BranchInfo(branch: "HEAD \(trimmed.prefix(7))", headPath: headPath)
                }
                return BranchInfo(branch: nil, headPath: headPath)
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return BranchInfo(branch: nil, headPath: nil)
    }

    static func currentBranch(in url: URL) -> String? {
        let path = url.standardizedFileURL.path(percentEncoded: false)

        if let branch = runGit(arguments: ["-C", path, "branch", "--show-current"]), !branch.isEmpty {
            return branch
        }

        if let shortHead = runGit(arguments: ["-C", path, "rev-parse", "--short", "HEAD"]), !shortHead.isEmpty {
            return "HEAD \(shortHead)"
        }

        return nil
    }

    private static func resolvedGitPath(named name: String, in worktreePath: String) -> String? {
        guard let raw = runGit(arguments: ["-C", worktreePath, "rev-parse", "--git-path", name]),
              !raw.isEmpty else { return nil }

        let url = raw.hasPrefix("/")
            ? URL(fileURLWithPath: raw)
            : URL(fileURLWithPath: raw, relativeTo: URL(fileURLWithPath: worktreePath))
        return url.standardizedFileURL.path(percentEncoded: false)
    }

    private static func runGit(arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments

        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 3.0)
        timer.setEventHandler {
            if process.isRunning {
                process.terminate()
            }
        }
        timer.resume()
        defer { timer.cancel() }

        // Drain stdout before waitUntilExit() to prevent POSIX pipe buffer deadlocks.
        let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }

        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A host's slice of the rail: the local machine (`host == nil`, always shown
/// at the top with no divider) or one remote host (shown behind a labeled
/// divider). Contains that host's directory groups.
struct HostSection: Identifiable {
    /// Stable identity for `ForEach` (the host name, or a sentinel for local).
    let id: String
    /// The remote host name, or `nil` for the local machine.
    let host: String?
    var groups: [TabGroup]
}

extension String {
    /// Cursor CLI's native `terminal-title-status.ts` trailing status formats.
    /// Ordered with more-specific suffixes before shorter prefixes (e.g.
    /// `"Working ..."` before `"Working"`).
    private static let trailingCursorStatusPatterns: [(suffix: String, glyph: String?)] = [
        (" - 📤 Moving to cloud", "◐"),
        (" - 📂 Loading conversation", "◐"),
        (" - 🔄 Reconnecting", "◐"),
        (" - ⌨️ Running shell command", "◐"),
        (" - ⌨ Running shell command", "◐"),
        (" - 🧭 Planning", "◐"),
        (" - ⏳ Working ···", "◐"),
        (" - ⏳ Working .··", "◓"),
        (" - ⏳ Working ..·", "◑"),
        (" - ⏳ Working ...", "◒"),
        (" - ⏳ Working", "◐"),
        (" - 📋 Queued", "◌"),
        (" - ❓ Waiting for you", "●"),
        (" - 🔐 Waiting for confirmation", "●"),
        (" - 📝 Reviewing changes", "◐"),
        (" - ✅ Ready", nil),
    ]

    private var trailingCursorStatusComponents: (glyph: String?, baseTitle: String)? {
        func matchSuffix(in candidate: String) -> (glyph: String?, prefix: String)? {
            for pattern in Self.trailingCursorStatusPatterns where candidate.hasSuffix(pattern.suffix) {
                let prefix = String(candidate.dropLast(pattern.suffix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !prefix.isEmpty else { return nil }
                return (pattern.glyph, prefix)
            }
            return nil
        }

        if let direct = matchSuffix(in: self) {
            return (direct.glyph, direct.prefix)
        }

        // Cursor CLI appends ` (<worktree>)` after the status when running inside
        // a git worktree: `<title> - ⏳ Working ... (<worktree>)`.
        if hasSuffix(")"),
           let openRange = range(of: " (", options: .backwards) {
            let parenIndex = index(after: openRange.lowerBound)
            let innerStart = index(after: parenIndex)
            let innerEnd = index(before: endIndex)
            if innerStart < innerEnd {
                let worktreeName = self[innerStart..<innerEnd]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !worktreeName.isEmpty {
                    let candidate = String(self[..<openRange.lowerBound])
                    if let matched = matchSuffix(in: candidate) {
                        let worktreeSuffix = String(self[openRange.lowerBound...])
                        return (matched.glyph, matched.prefix + worktreeSuffix)
                    }
                }
            }
        }

        return nil
    }

    /// True when the title includes an explicit trailing native agent status
    /// suffix (such as Cursor CLI's `" - ⏳ Working ..."` or `" - ✅ Ready"`).
    var hasTrailingNativeAgentStatus: Bool {
        trailingCursorStatusComponents != nil
    }

    /// Converts Cursor CLI's trailing native status text into compact Codex-like
    /// monochrome glyphs so narrow tab labels keep execution state visible without
    /// prominent emoji. Cursor's four native Working frames drive `◐ ◓ ◑ ◒`;
    /// waiting and queued states use stable glyphs, and Ready removes the status.
    var hoistingTrailingAgentStatusPrefix: String {
        guard let parsed = trailingCursorStatusComponents else { return self }
        guard let glyph = parsed.glyph else { return parsed.baseTitle }
        return "\(glyph) \(parsed.baseTitle)"
    }

    var strippingNotificationBellPrefix: String {
        var result = self
        while result.hasPrefix("🔔 ") {
            result.removeFirst(2)
        }
        return result
    }

    var strippingBellPrefix: String {
        var result = strippingNotificationBellPrefix.hoistingTrailingAgentStatusPrefix
        // Strip a leading status-glyph decoration (e.g. Claude Code's "✳ …"
        // prefix or a hoisted Cursor CLI glyph): a single symbol/punctuation
        // char that isn't a path char (`/`, `~`, `.`) followed by a space. Keep
        // it generic so any agent's spinner glyph is removed without enumerating
        // every codepoint.
        while result.count > 2,
              let first = result.first,
              first != " ", first != "/", first != "~", first != ".",
              !first.isLetter, !first.isNumber,
              result[result.index(after: result.startIndex)] == " " {
            result.removeFirst(2)
        }
        return result
    }

    var leadingStatusGlyphPrefix: String {
        let stripped = strippingNotificationBellPrefix.hoistingTrailingAgentStatusPrefix
        let remainder = stripped.strippingBellPrefix
        guard remainder.count < stripped.count else { return "" }
        return String(stripped.prefix(stripped.count - remainder.count))
    }
}

enum TabTitleMarqueePace {
    case automatic
    case hover
}

enum TabTitleMarqueeMetrics {
    private static let automaticPointsPerSecond: CGFloat = 32
    private static let hoverPointsPerSecond: CGFloat = 22
    private static let automaticMinimumDuration: TimeInterval = 1.8
    private static let hoverMinimumDuration: TimeInterval = 2.4

    static let overflowTolerance: CGFloat = 1
    static let endPause: TimeInterval = 0.9

    static func travelDistance(textWidth: CGFloat, viewportWidth: CGFloat) -> CGFloat {
        guard viewportWidth > 0 else { return 0 }
        let overflow = textWidth - viewportWidth
        return overflow > overflowTolerance ? ceil(overflow) : 0
    }

    static func duration(distance: CGFloat, pace: TabTitleMarqueePace) -> TimeInterval {
        guard distance > 0 else { return 0 }
        switch pace {
        case .automatic:
            return max(automaticMinimumDuration, TimeInterval(distance / automaticPointsPerSecond))
        case .hover:
            return max(hoverMinimumDuration, TimeInterval(distance / hoverPointsPerSecond))
        }
    }

    static func startDelay(for pace: TabTitleMarqueePace) -> TimeInterval {
        switch pace {
        case .automatic: return 0.7
        case .hover: return 0.2
        }
    }
}

@MainActor
private final class TabTitleMarqueeAnimator: ObservableObject {
    @Published private(set) var offset: CGFloat = 0
    @Published private(set) var isRunning = false
    private(set) var activePace: TabTitleMarqueePace?

    private var animationTask: Task<Void, Never>?
    private var runID = 0

    func start(distance: CGFloat, pace: TabTitleMarqueePace) {
        stop()
        guard distance > 0 else { return }

        runID &+= 1
        let currentRunID = runID
        activePace = pace
        let duration = TabTitleMarqueeMetrics.duration(distance: distance, pace: pace)
        let startDelay = TabTitleMarqueeMetrics.startDelay(for: pace)

        animationTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.nanoseconds(startDelay))
                guard let self, self.runID == currentRunID, !Task.isCancelled else { return }

                self.isRunning = true
                withAnimation(.linear(duration: duration)) {
                    self.offset = -distance
                }

                try await Task.sleep(nanoseconds: Self.nanoseconds(
                    duration + TabTitleMarqueeMetrics.endPause
                ))
                guard self.runID == currentRunID, !Task.isCancelled else { return }
                self.resetPresentation()
                self.animationTask = nil
            } catch {
                // Cancellation is expected when the title, layout, or window changes.
            }
        }
    }

    func stop() {
        runID &+= 1
        animationTask?.cancel()
        animationTask = nil
        resetPresentation()
    }

    private func resetPresentation() {
        activePace = nil
        guard offset != 0 || isRunning else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            offset = 0
            isRunning = false
        }
    }

    private static func nanoseconds(_ duration: TimeInterval) -> UInt64 {
        UInt64(max(0, duration) * 1_000_000_000)
    }

    deinit {
        animationTask?.cancel()
    }
}

private struct TabTitleViewportWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// A single-line tab title that reveals an overflowing tail once, then restores
/// the normal ellipsis. Pointer entry requests another, slower pass.
private struct TabTitleMarqueeText: View {
    let text: String
    let font: Font
    let measurementFont: NSFont
    let isHovered: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.ghosttyIsInteractiveResizing) private var isInteractiveResizing
    @StateObject private var animator = TabTitleMarqueeAnimator()
    @State private var viewportWidth: CGFloat = 0
    @State private var cachedTextWidth: CGFloat?
    @State private var automaticallyPresentedText: String?

    var body: some View {
        Text(text)
            .font(font)
            .lineLimit(1)
            .truncationMode(.tail)
            .opacity(animator.isRunning ? 0 : 1)
            .overlay(alignment: .leading) {
                if animator.isRunning {
                    Text(text)
                        .font(font)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .offset(x: animator.offset)
                        .accessibilityHidden(true)
                }
            }
            .clipped()
            .background {
                // Suspend per-row GeometryReader preference reporting while
                // interactively dragging a sidebar or split divider to avoid
                // double-layout passes and text re-measurement on every pixel.
                if !isInteractiveResizing {
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: TabTitleViewportWidthKey.self,
                            value: proxy.size.width
                        )
                    }
                }
            }
            .onPreferenceChange(TabTitleViewportWidthKey.self, perform: viewportDidChange)
            .onAppear {
                cachedTextWidth = computeTextWidth()
                startAutomaticPassIfNeeded()
            }
            .onChange(of: isInteractiveResizing) { _, resizing in
                if resizing {
                    animator.stop()
                }
            }
            .onChange(of: text) { _, _ in
                cachedTextWidth = computeTextWidth()
                animator.stop()
                automaticallyPresentedText = nil
                startAutomaticPassIfNeeded()
            }
            .onChange(of: measurementFont) { _, _ in
                cachedTextWidth = computeTextWidth()
            }
            .onChange(of: isHovered) { _, hovering in
                if hovering, !isInteractiveResizing {
                    startPass(.hover)
                }
            }
            .onChange(of: reduceMotion) { _, shouldReduceMotion in
                animator.stop()
                if !shouldReduceMotion {
                    automaticallyPresentedText = nil
                    startAutomaticPassIfNeeded()
                }
            }
            .onDisappear {
                animator.stop()
            }
    }

    private func computeTextWidth() -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: measurementFont]).width)
    }

    private var measuredTextWidth: CGFloat {
        cachedTextWidth ?? computeTextWidth()
    }

    private func travelDistance(for width: CGFloat) -> CGFloat {
        TabTitleMarqueeMetrics.travelDistance(
            textWidth: measuredTextWidth,
            viewportWidth: width
        )
    }

    private func viewportDidChange(_ width: CGFloat) {
        guard !isInteractiveResizing, width > 0 else { return }
        guard abs(width - viewportWidth) > 0.5 else { return }
        viewportWidth = width

        let distance = travelDistance(for: width)
        guard distance > 0 else {
            animator.stop()
            automaticallyPresentedText = nil
            return
        }

        if let activePace = animator.activePace {
            animator.start(distance: distance, pace: activePace)
        } else {
            startAutomaticPassIfNeeded(distance: distance)
        }
    }

    private func startAutomaticPassIfNeeded(distance: CGFloat? = nil) {
        guard automaticallyPresentedText != text else { return }
        startPass(isHovered ? .hover : .automatic, distance: distance)
    }

    private func startPass(_ pace: TabTitleMarqueePace, distance: CGFloat? = nil) {
        guard !reduceMotion else { return }
        let resolvedDistance = distance ?? travelDistance(for: viewportWidth)
        guard resolvedDistance > 0 else { return }

        // A hover pass also satisfies the one-time automatic reveal.
        automaticallyPresentedText = text
        animator.start(distance: resolvedDistance, pace: pace)
    }
}

/// Renders a compact Codex-like monochrome status glyph in front of a tab title
/// when the foreground agent has no native OSC title indicator.
private struct AgentTabStatusGlyphView: View {
    let status: AgentTabExecutionStatus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        switch status {
        case .working:
            if reduceMotion {
                glyphText(AgentExecutionStatusGlyph.workingFrames[0])
            } else {
                AnimatedAgentWorkingGlyphView()
            }
        case .waiting:
            glyphText(AgentExecutionStatusGlyph.waitingGlyph)
        }
    }

    private func glyphText(_ glyph: String) -> some View {
        Text(glyph)
            .font(.system(size: 12, weight: .regular))
            .fixedSize()
            .accessibilityHidden(true)
    }
}

/// Leaf view subscribing to the shared demand-driven spinner clock so only the
/// single glyph re-renders during execution without disturbing marquee state.
private struct AnimatedAgentWorkingGlyphView: View {
    @ObservedObject private var clock = AgentStatusSpinnerClock.shared
    @State private var consumerID = UUID()

    var body: some View {
        let frame = AgentExecutionStatusGlyph.glyph(for: .working, frameIndex: clock.frameIndex)
            ?? AgentExecutionStatusGlyph.workingFrames[0]
        Text(frame)
            .font(.system(size: 12, weight: .regular))
            .fixedSize()
            .accessibilityHidden(true)
            .onAppear {
                clock.addConsumer(consumerID)
            }
            .onDisappear {
                clock.removeConsumer(consumerID)
            }
    }
}

/// A single row in the vertical tab rail.
private struct TabRow: View {
    struct TitleSegment: Identifiable {
        let id: String
        let text: String
        let isFocused: Bool
        var agentSource: String?
        var isVisualAgent: Bool = false
        var synthesizedStatus: AgentTabExecutionStatus?
    }

    let tab: WindowTabsModel.Tab
    /// The text segments to show for this row. Split tabs have multiple
    /// segments, separated by a visible `|`; non-split tabs have one segment.
    let displayTitles: [TitleSegment]
    let isHovered: Bool
    /// The keyboard-shortcut label to reveal at the trailing edge (e.g. `⌘1`),
    /// or `nil` to hide it. Non-nil only while ⌘ is held and the tab has a
    /// numeric shortcut.
    let shortcutHint: String?
    var suppressSelection: Bool = false
    let onSelect: () -> Void
    let onClose: () -> Void

    private var isEffectivelySelected: Bool {
        tab.isSelected && !suppressSelection
    }

    var body: some View {
        HStack(spacing: 6) {
            leadingIndicator

            titleSegments
                .layoutPriority(1)

            // Trailing accessory. Hover shows the Chrome-style close button;
            // while ⌘ is held, reveal this tab's shortcut hint; otherwise show
            // a compact state pill for sleeping tabs.
            if isHovered {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            } else if let shortcutHint {
                CommandShortcutKeycapBadge(
                    shortcut: shortcutHint,
                    style: .inline,
                    compact: true
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Keyboard shortcut")
                .accessibilityValue(shortcutHint)
            } else if let badgeTitle = tab.residencyState.badgeTitle {
                reclaimedBadge(title: badgeTitle)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 25)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(backgroundColor)
        )
        .overlay {
            if let borderColor = reclaimedBorderColor {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        borderColor,
                        style: StrokeStyle(lineWidth: 0.75, dash: [3, 2.5]))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(VerticalTabRail.displayTitle(tab.title, agentSessionTitle: tab.agentSessionTitle))
        .accessibilityValue(tab.residencyState.accessibilityStatusLabel ?? "")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, onSelect)
    }

    private var resolvedVisualStatus: TabRailVisualStatus {
        let combined = WindowTabsModel.combinedExecutionStatus(
            displayTitles.map(\.synthesizedStatus)
                + [TabRailAgentResolver.effectiveExecutionStatus(
                    for: tab.title,
                    hookExecutionStatus: tab.agentExecutionStatus
                )]
        )
        return TabRailVisualStatus.resolve(
            hasAgentAttention: tab.hasAgentAttention,
            hasBell: tab.hasBell,
            hasUnseenAgentCompletion: tab.hasUnseenAgentCompletion,
            executionStatus: combined,
            residencyState: tab.residencyState,
            tabColor: tab.tabColor
        )
    }

    private var leadingAgentSource: String? {
        displayTitles.count > 1
            ? (displayTitles.first?.agentSource ?? tab.agentSource)
            : (tab.agentSource ?? displayTitles.first?.agentSource)
    }

    private var leadingIsVisualAgent: Bool {
        displayTitles.count > 1
            ? (displayTitles.first?.isVisualAgent ?? tab.isVisualAgent)
            : (tab.isVisualAgent || displayTitles.first?.isVisualAgent == true)
    }

    @ViewBuilder
    private var leadingIndicator: some View {
        let status = resolvedVisualStatus
        let isWorking = status == .working
        let isReclaimed = status == .hibernated || status == .restoredDeferred
        let showsTerminalStamp = (leadingAgentSource?.isEmpty == false) && !leadingIsVisualAgent

        VStack(spacing: 2.5) {
            ZStack {
                if let source = leadingAgentSource, !source.isEmpty {
                    AgentBrandIcon(source: source, size: isWorking ? 13 : 14)
                        .opacity(isReclaimed ? 0.48 : 1.0)
                } else {
                    Image(systemName: "terminal")
                        .font(.system(size: isWorking ? 10.5 : 11.5, weight: isEffectivelySelected ? .medium : .regular))
                        .foregroundStyle(isEffectivelySelected ? AdeckHighlight.foreground : Color.secondary.opacity(0.82))
                        .opacity(isReclaimed ? 0.48 : 1.0)
                }
            }
            .frame(width: isWorking ? 13 : 14, height: isWorking ? 13 : 14)
            .overlay(alignment: .bottomTrailing) {
                if showsTerminalStamp {
                    TabRailTerminalMicroStampView(isSelected: isEffectivelySelected)
                        .opacity(isReclaimed ? 0.55 : 1.0)
                        .offset(x: 3, y: 1.5)
                }
            }
            .overlay(alignment: .bottomLeading) {
                switch status {
                case .attention:
                    Circle()
                        .fill(TabRailAdaptiveColor.attentionRedColor)
                        .frame(width: 6.5, height: 6.5)
                        .overlay(Circle().stroke(Color(nsColor: .underPageBackgroundColor), lineWidth: 1.2))
                        .offset(x: -2, y: 1.5)
                case .completed:
                    Circle()
                        .fill(TabRailAdaptiveColor.runningGreenColor)
                        .frame(width: 6.5, height: 6.5)
                        .overlay(Circle().stroke(Color(nsColor: .underPageBackgroundColor), lineWidth: 1.2))
                        .offset(x: -2, y: 1.5)
                case .bell:
                    Circle()
                        .fill(TabRailAdaptiveColor.bellColor)
                        .frame(width: 6.5, height: 6.5)
                        .overlay(Circle().stroke(Color(nsColor: .underPageBackgroundColor), lineWidth: 1.2))
                        .offset(x: -2, y: 1.5)
                case .hibernated:
                    Image(systemName: "moon.zzz.fill")
                        .font(.system(size: 6.0, weight: .semibold))
                        .foregroundStyle(Color.indigo)
                        .frame(width: 8.5, height: 8.5)
                        .background(Color(nsColor: .underPageBackgroundColor), in: Circle())
                        .offset(x: -2.5, y: 1.5)
                case .restoredDeferred:
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 6.0, weight: .semibold))
                        .foregroundStyle(reclaimedSymbolColor)
                        .frame(width: 8.5, height: 8.5)
                        .background(Color(nsColor: .underPageBackgroundColor), in: Circle())
                        .offset(x: -2.5, y: 1.5)
                case .tabColorAccent:
                    if let color = tab.tabColor.adaptiveGroupColor {
                        Circle()
                            .fill(Color(nsColor: color))
                            .frame(width: 5.5, height: 5.5)
                            .overlay(Circle().stroke(Color(nsColor: .underPageBackgroundColor), lineWidth: 1.1))
                            .offset(x: -2, y: 1.5)
                    }
                case .working, .idle:
                    EmptyView()
                }
            }

            if isWorking {
                HStack(spacing: 2.1) {
                    ForEach(0..<3, id: \.self) { idx in
                        Circle()
                            .fill(TabRailAdaptiveColor.runningGreenColor.opacity(idx == 1 ? 0.85 : 0.45))
                            .frame(width: 2.5, height: 2.5)
                    }
                }
            }
        }
        .frame(width: 18, height: 22)
    }

    private func reclaimedBadge(title: String) -> some View {
        let isHibernated = tab.residencyState == .hibernated
        return Text(title)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(isHibernated ? Color.indigo : Color.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                Capsule()
                    .fill(isHibernated ? Color.indigo.opacity(0.13) : Color.primary.opacity(0.07))
            )
            .fixedSize()
    }

    private var titleSegments: some View {
        Group {
            if displayTitles.count <= 1, let only = displayTitles.first {
                segmentText(only, segmentIndex: 0, priority: 1, maxWidth: .infinity)
            } else {
                HStack(spacing: 3) {
                    ForEach(Array(displayTitles.enumerated()), id: \.element.id) { item in
                        if item.offset > 0 { separator }
                        segmentText(
                            item.element,
                            segmentIndex: item.offset,
                            priority: item.element.isFocused ? 10 : 1,
                            minWidth: item.element.isFocused ? 36 : nonFocusedMinWidth,
                            maxWidth: item.element.isFocused ? .infinity : nonFocusedMaxWidth)
                    }
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .clipped()
    }

    private func segmentText(
        _ segment: TitleSegment,
        segmentIndex: Int,
        priority: Double,
        minWidth: CGFloat? = nil,
        maxWidth: CGFloat?
    ) -> some View {
        HStack(spacing: 4) {
            if displayTitles.count > 1 && segmentIndex > 0 {
                if let source = segment.agentSource, !source.isEmpty {
                    AgentBrandIcon(source: source, size: 11)
                        .opacity(tab.titleOpacity)
                } else {
                    Image(systemName: "terminal")
                        .font(.system(size: 9.5, weight: segment.isFocused ? .medium : .regular))
                        .foregroundStyle(titleColor(focused: segment.isFocused))
                        .opacity(tab.titleOpacity * 0.8)
                }
            }
            titleText(segment.text, focused: segment.isFocused)
        }
        .layoutPriority(priority)
        .frame(minWidth: minWidth ?? (segment.isFocused ? 36 : 0), maxWidth: maxWidth, alignment: .leading)
    }

    private func titleText(_ title: String, focused: Bool) -> some View {
        let emphasized = focused && displayTitles.count > 1
        return TabTitleMarqueeText(
            text: title,
            font: .system(size: 12, weight: emphasized ? .medium : .regular),
            measurementFont: .systemFont(ofSize: 12, weight: emphasized ? .medium : .regular),
            isHovered: isHovered
        )
            .foregroundStyle(titleColor(focused: focused))
            .opacity(tab.titleOpacity)
    }

    private var nonFocusedMinWidth: CGFloat {
        displayTitles.count <= 2 ? 52 : 20
    }

    private var nonFocusedMaxWidth: CGFloat {
        displayTitles.count <= 2 ? 72 : 42
    }

    private var separator: some View {
        Text("|")
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .fixedSize()
            .layoutPriority(5)
    }

    private var focusedIndex: Int {
        displayTitles.firstIndex { $0.isFocused } ?? 0
    }

    /// Splits a tab title of the form `[…]user@host:path` into its host and the
    /// trailing path. Anchored on `@` so a leading decoration (e.g. the bell
    /// prefix) or the user name doesn't matter: the host is the run
    /// between `@` and the next `:`. As a fallback, also recognizes a title
    /// that is still the typed SSH command itself, e.g. `ssh user@host`.
    static func parseHostTitle(_ title: String) -> (host: String?, path: String) {
        if isLocalTransferCommandTitle(title) {
            return (nil, title)
        }
        guard let at = title.firstIndex(of: "@") else {
            return (parseSshCommandHost(title), title)
        }
        let afterAt = title.index(after: at)
        guard let colon = title[afterAt...].firstIndex(of: ":") else {
            guard let host = parseSshCommandHost(title) else { return (nil, title) }
            return (host, title)
        }
        let host = title[afterAt..<colon]
        guard !host.isEmpty,
              !host.contains(" "),
              !host.contains("/") else { return (nil, title) }
        let path = title[title.index(after: colon)...]
            .trimmingCharacters(in: .whitespaces)
        return (String(host), path.isEmpty ? title : path)
    }

    private static func isLocalTransferCommandTitle(_ title: String) -> Bool {
        let tokens = title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split { $0.isWhitespace }
            .map(String.init)
        for token in tokens {
            let executable = (token.split(separator: "/").last.map(String.init) ?? token).lowercased()
            if executable == "env" { continue }
            if token.contains("="), !token.hasPrefix("="), !token.hasPrefix("-") { continue }
            return executable == "git"
                || executable.hasPrefix("git-")
                || ["scp", "sftp", "rsync", "hg", "svn", "rclone", "borg"].contains(executable)
        }
        return false
    }

    /// Some SSH sessions leave the tab title as the command itself, e.g.
    /// `ssh alice@198.51.100.55` or `adeck +ssh --terminfo=false -- user@host`,
    /// without the later `user@host:path` form. Returns the token index where
    /// the SSH arguments begin.
    static func sshArgumentsStartIndex(in tokens: [String]) -> Int? {
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            let executable = token.contains("/")
                ? token.split(separator: "/").last.map(String.init) ?? token
                : token
            if executable == "ssh" {
                return index + 1
            }
            let lower = executable.lowercased()
            if ["adeck", "ghostty"].contains(lower),
               index + 1 < tokens.count,
               tokens[index + 1] == "+ssh" {
                var argIndex = index + 2
                while argIndex < tokens.count {
                    let arg = tokens[argIndex]
                    if arg == "--" {
                        return argIndex + 1
                    }
                    if !arg.hasPrefix("--") {
                        return argIndex
                    }
                    argIndex += 1
                }
                return nil
            }
            if executable == "env" {
                index += 1
                continue
            }
            if token.contains("="), !token.hasPrefix("="), !token.hasPrefix("-") {
                index += 1
                continue
            }
            return nil
        }
        return nil
    }

    private static func parseSshCommandHost(_ title: String) -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = trimmed.split { $0.isWhitespace }.map(String.init)
        guard var i = sshArgumentsStartIndex(in: tokens) else {
            return nil
        }
        var destination: String?
        while i < tokens.count {
            let token = tokens[i]
            if token == "--" {
                if i + 1 < tokens.count { destination = tokens[i + 1] }
                break
            }
            if token.hasPrefix("-") {
                if sshOptionTakesSeparateValue(token), i + 1 < tokens.count { i += 1 }
                i += 1
                continue
            }
            destination = token
            break
        }

        guard let destination else { return nil }
        let host = destination.split(separator: "@").last.map(String.init) ?? destination
        guard !host.isEmpty,
              !host.contains(" "),
              !host.contains("/") else { return nil }
        return host
    }

    private static func sshOptionTakesSeparateValue(_ option: String) -> Bool {
        switch option {
        case "-b", "-c", "-D", "-E", "-e", "-F", "-I", "-i", "-J", "-L",
             "-l", "-m", "-O", "-o", "-p", "-Q", "-R", "-S", "-W", "-w":
            return true
        default:
            return false
        }
    }

    private var backgroundColor: Color {
        if isEffectivelySelected {
            return TabRailStyle.accent.opacity(0.13)
        }
        switch tab.residencyState {
        case .hibernated:
            return Color.indigo.opacity(isHovered ? 0.11 : 0.045)
        case .restoredDeferred:
            return Color.primary.opacity(isHovered ? 0.07 : 0.025)
        case .live:
            return isHovered ? Color.primary.opacity(0.065) : .clear
        }
    }

    private var reclaimedBorderColor: Color? {
        switch tab.residencyState {
        case .live:
            return nil
        case .hibernated:
            if isEffectivelySelected { return TabRailStyle.accent.opacity(0.45) }
            return Color.indigo.opacity(isHovered ? 0.50 : 0.30)
        case .restoredDeferred:
            if isEffectivelySelected { return TabRailStyle.accent.opacity(0.45) }
            return Color.primary.opacity(isHovered ? 0.28 : 0.17)
        }
    }

    private var reclaimedSymbolColor: Color {
        switch tab.residencyState {
        case .hibernated:
            return .indigo
        case .restoredDeferred:
            if let color = tab.tabColor.adaptiveGroupColor {
                return Color(nsColor: color).opacity(0.85)
            }
            return Color.secondary.opacity(0.85)
        case .live:
            return .secondary
        }
    }

    private func titleColor(focused: Bool) -> Color {
        if isEffectivelySelected { return focused ? Color.primary : Color.secondary }
        return Color.secondary
    }

    /// High-priority notification dots that take precedence over residency icons.
    private var priorityAttentionDotColor: Color? {
        if tab.hasAgentAttention { return TabRailAdaptiveColor.attentionRedColor }
        if tab.hasUnseenAgentCompletion { return TabRailAdaptiveColor.runningGreenColor }
        if tab.hasBell { return TabRailAdaptiveColor.bellColor }
        return nil
    }
}

// MARK: - Context Menu

/// Builds the right-click context menu for a rail tab, mirroring the native
/// top tab bar menu: close actions, move to a new window, show all tabs,
/// rename, and the tab color palette.
@MainActor
func makeTabContextMenu(
    tab: WindowTabsModel.Tab,
    model: WindowTabsModel
) -> NSMenu {
    let menu = NSMenu()
    // We compute enabled state ourselves rather than relying on the responder
    // chain, so disable AppKit's automatic enabling.
    menu.autoenablesItems = false

    let actions = TabMenuActions(tab: tab, model: model)
    let count = model.tabCount
    let autoGroup = verticalTabRailAutoGroupEnabled()
    let visualTabs = WindowTabsModel.visualOrder(for: model.tabs, autoGroup: autoGroup)
    let visualIndex = visualTabs.firstIndex(where: { $0.id == tab.id }) ?? (model.index(of: tab) ?? 0)
    let hasTabsBelow = visualIndex < visualTabs.count - 1

    func add(
        _ title: String,
        _ selector: Selector,
        symbol: String? = nil,
        enabled: Bool = true
    ) {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = actions
        // `target` is weak, so anchor `actions` via the strong `representedObject`
        // to keep it alive for as long as the menu is displayed.
        item.representedObject = actions
        item.isEnabled = enabled
        if let symbol { item.setImageIfDesired(systemSymbolName: symbol) }
        menu.addItem(item)
    }

    add(String(localized: "Duplicate Tab"), #selector(TabMenuActions.duplicateTab(_:)),
        symbol: "plus.square.on.square")
    menu.addItem(.separator())
    add(String(localized: "Close Tab"), #selector(TabMenuActions.closeTab(_:)), symbol: "xmark")
    add(String(localized: "Close Other Tabs"), #selector(TabMenuActions.closeOtherTabs(_:)),
        symbol: "xmark", enabled: count > 1)
    add(String(localized: "Close Tabs Below"), #selector(TabMenuActions.closeTabsBelow(_:)),
        symbol: "arrow.down.to.line", enabled: hasTabsBelow)
    add(String(localized: "Move Tab to New Window"), #selector(TabMenuActions.moveTabToNewWindow(_:)),
        symbol: "macwindow.on.rectangle", enabled: count > 1)
    add(String(localized: "Show All Tabs"), #selector(TabMenuActions.showAllTabs(_:)))

    menu.addItem(.separator())
    if let pwd = tab.pwd, !pwd.isEmpty {
        add(String(localized: "Copy Working Directory"), #selector(TabMenuActions.copyWorkingDirectory(_:)),
            symbol: "doc.on.doc")
        if FileManager.default.fileExists(atPath: pwd) {
            add(String(localized: "Reveal Directory in Finder"), #selector(TabMenuActions.revealWorkingDirectory(_:)),
                symbol: "folder")
        }
    }
    add(String(localized: "Copy Tab Title"), #selector(TabMenuActions.copyTabTitle(_:)),
        symbol: "doc.on.doc")

    let resumeItem = AgentSessionActions.resumeLastSessionMenuItem(for: actions.controller)
    let binding = AgentSessionActions.binding(for: actions.controller)
    let visualToggleMode = actions.controller?.visualAgentTitlebarToggleMode ?? .hidden
    if visualToggleMode != .hidden || resumeItem != nil || binding != nil {
        menu.addItem(.separator())
        switch visualToggleMode {
        case .canSwitchToTerminal:
            add(
                String(localized: "View in Terminal"),
                #selector(TabMenuActions.toggleVisualAgentView(_:)),
                symbol: "terminal")
        case .canSwitchToVisual:
            add(
                String(localized: "Open Visual Agent View"),
                #selector(TabMenuActions.toggleVisualAgentView(_:)),
                symbol: "sparkles")
        case .hidden:
            break
        }
        if let resumeItem { menu.addItem(resumeItem) }
        if let binding {
            add(
                String(localized: "Copy Session ID"),
                #selector(TabMenuActions.copySessionID(_:)),
                symbol: "doc.on.clipboard")
            if AgentResumeCommand.command(agentID: binding.agentID, sessionID: binding.sessionID) != nil {
                add(
                    String(localized: "Copy Resume Command"),
                    #selector(TabMenuActions.copyResumeCommand(_:)),
                    symbol: "terminal")
            }
            if let forkItem = AgentSessionActions.forkSessionMenuItem(for: actions.controller) {
                menu.addItem(forkItem)
            }
        }
    }

    menu.addItem(.separator())

    // Auto-grouping toggle (checkbox). Reflects the shared preference and
    // flips it for every rail at once.
    let groupItem = NSMenuItem(
        title: String(localized: "Group Tabs by Directory"),
        action: #selector(TabMenuActions.toggleAutoGroup(_:)),
        keyEquivalent: "")
    groupItem.target = actions
    groupItem.representedObject = actions
    groupItem.state = autoGroup ? .on : .off
    groupItem.setImageIfDesired(systemSymbolName: "square.stack.3d.up")
    menu.addItem(groupItem)

    menu.addItem(.separator())

    add(String(localized: "Rename Tab…"), #selector(TabMenuActions.renameTab(_:)), symbol: "pencil.line")
    if tab.isHibernated {
        add(String(localized: "Wake Sleeping Tab"), #selector(TabMenuActions.wakeHibernatedTab(_:)), symbol: "sunrise")
    } else if tab.hasDeferredSurfaces {
        add(String(localized: "Restore Tab"), #selector(TabMenuActions.wakeHibernatedTab(_:)), symbol: "clock.arrow.circlepath")
    } else if AgentSessionActions.binding(for: actions.controller) != nil {
        add(String(localized: "Sleep Agent Tab"), #selector(TabMenuActions.sleepAgentTab(_:)), symbol: "moon.zzz")
    }

    // Tab color palette, reusing the same SwiftUI view as the top tab menu.
    let paletteItem = NSMenuItem()
    let hostingView = NSHostingView(rootView: TabColorMenuView(
        selectedColor: (tab.window as? TerminalWindow)?.tabColor ?? .none,
        onSelect: { [weak model] color in
            (tab.window as? TerminalWindow)?.tabColor = color
            // Reflect the new color in the rail's leading indicator immediately.
            model?.rebuild()
        }
    ))
    hostingView.frame.size = hostingView.intrinsicContentSize
    paletteItem.view = hostingView
    menu.addItem(paletteItem)

    return menu
}

/// Holds the closures/targets for a tab's context menu items. NSMenuItem's
/// `target` is weak, so an instance is retained via each item's
/// `representedObject` for the lifetime of the menu.
@MainActor
private final class TabMenuActions: NSObject {
    private let tab: WindowTabsModel.Tab
    private weak var model: WindowTabsModel?

    init(tab: WindowTabsModel.Tab, model: WindowTabsModel) {
        self.tab = tab
        self.model = model
        super.init()
    }

    fileprivate var controller: TerminalController? {
        tab.window.windowController as? TerminalController
    }

    @objc func duplicateTab(_ sender: Any?) {
        var config = Ghostty.SurfaceConfiguration()
        if let pwd = tab.pwd, !pwd.isEmpty {
            config.workingDirectory = pwd
        }
        let parentSurface = controller?.focusedSurface ?? controller?.surfaceTree.first
        NotificationCenter.default.post(
            name: Ghostty.Notification.ghosttyNewTab,
            object: parentSurface,
            userInfo: [Ghostty.Notification.NewSurfaceConfigKey: config]
        )
    }

    @objc func closeTab(_ sender: Any?) {
        controller?.closeTab(sender)
    }

    @objc func closeOtherTabs(_ sender: Any?) {
        controller?.closeOtherTabs(sender)
    }

    @objc func closeTabsBelow(_ sender: Any?) {
        guard let model else { return }
        let autoGroup = verticalTabRailAutoGroupEnabled()
        let visualTabs = WindowTabsModel.visualOrder(for: model.tabs, autoGroup: autoGroup)
        guard let visualIndex = visualTabs.firstIndex(where: { $0.id == tab.id }),
              visualIndex < visualTabs.count - 1 else { return }
        let belowWindows = visualTabs[(visualIndex + 1)...].map(\.window)
        let anchor = model.tabs.first(where: \.isSelected)?.window ?? tab.window
        GroupCloseActions.close(
            belowWindows,
            anchor: anchor,
            messageText: String(localized: "Close Tabs Below?"),
            informativeText: String(localized: "At least one tab below still has a running process. If you close them the processes will be killed."),
            actionName: String(localized: "Close Tabs Below")
        )
    }

    @objc func copyWorkingDirectory(_ sender: Any?) {
        guard let pwd = tab.pwd, !pwd.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pwd, forType: .string)
    }

    @objc func revealWorkingDirectory(_ sender: Any?) {
        guard let pwd = tab.pwd, !pwd.isEmpty, FileManager.default.fileExists(atPath: pwd) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: pwd)])
    }

    @objc func copyTabTitle(_ sender: Any?) {
        let title = VerticalTabRail.displayTitle(tab.title, agentSessionTitle: tab.agentSessionTitle)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(title, forType: .string)
    }

    @objc func copyResumeCommand(_ sender: Any?) {
        AgentSessionActions.copyResumeCommand(from: controller)
    }

    @objc func moveTabToNewWindow(_ sender: Any?) {
        tab.window.moveTabToNewWindow(sender)
        // The tab leaves this group; refresh the rail once AppKit settles.
        if let model {
            DispatchQueue.main.async { model.rebuild() }
        }
    }

    @objc func showAllTabs(_ sender: Any?) {
        tab.window.toggleTabOverview(sender)
    }

    @objc func toggleAutoGroup(_ sender: Any?) {
        // Persist the flipped value; every rail's `@AppStorage` observes this
        // key and re-renders automatically.
        UserDefaults.standard.set(
            !verticalTabRailAutoGroupEnabled(),
            forKey: verticalTabRailAutoGroupKey)
    }

    @objc func renameTab(_ sender: Any?) {
        // Focus the target tab so the rename sheet attaches to it, then prompt.
        model?.select(tab)
        controller?.promptTabTitle()
    }

    @objc func copySessionID(_ sender: Any?) {
        AgentSessionActions.copySessionID(from: controller)
    }

    @objc func forkSession(_ sender: Any?) {
        AgentSessionActions.forkSession(from: controller)
    }

    @objc func toggleVisualAgentView(_ sender: Any?) {
        model?.select(tab)
        _ = controller?.toggleVisualAgentAndTerminal()
    }

    @objc func sleepAgentTab(_ sender: Any?) {
        guard let controller else { return }
        _ = AgentHibernationController.shared.hibernateIfEligible(
            controller: controller,
            manual: true
        )
        model?.rebuild()
    }

    @objc func wakeHibernatedTab(_ sender: Any?) {
        controller?.wakeHibernatedTab()
        model?.rebuild()
    }
}

/// Builds the right-click context menu for a directory group's header: close
/// the whole group, close every other group, and the group's persisted name and
/// color.
@MainActor
func makeGroupContextMenu(
    group: TabGroup,
    model: WindowTabsModel
) -> NSMenu {
    let menu = NSMenu()
    // We compute enabled state ourselves rather than relying on the responder
    // chain, so disable AppKit's automatic enabling.
    menu.autoenablesItems = false

    let actions = GroupMenuActions(group: group, model: model)
    let hasOtherGroups = model.tabCount > group.allTabs.count
    let anchorWindow = model.tabs.first(where: \.isSelected)?.window ?? group.allTabs.first?.window

    if let localPath = group.gitPath {
        let directoryURL = URL(fileURLWithPath: localPath, isDirectory: true)
        let config = WorkspaceProjectConfigCache.shared.config(for: directoryURL)
        let subProjectAdd: WorkspaceSubProjectAddContext?
        let subProjectRename: WorkspaceSubProjectRenameContext?
        let subProjectRemove: WorkspaceSubProjectRemoveContext?
        if let parentPath = group.parentWorkspacePath {
            let parentURL = URL(fileURLWithPath: parentPath, isDirectory: true)
            let parentConfig = WorkspaceProjectConfigCache.shared.config(for: parentURL)
            let subProject = parentConfig.subProjects.first(where: {
                WorkspaceCanonicalPathCache.shared.canonicalPath(for: $0.path)
                    == WorkspaceCanonicalPathCache.shared.canonicalPath(for: localPath)
            }) ?? WorkspaceProject(
                id: "sub:\(localPath)",
                name: group.label,
                url: directoryURL,
                configuredPath: nil,
                isPrimary: false,
                exists: WorkspaceProjectActions.directoryExists(at: directoryURL)
            )
            subProjectAdd = nil
            subProjectRename = WorkspaceSubProjectRenameContext(
                project: subProject,
                workspaceRootURL: parentURL,
                onRenamed: { model.rebuild() }
            )
            subProjectRemove = WorkspaceSubProjectRemoveContext(
                project: subProject,
                workspaceRootURL: parentURL,
                onRemoved: { model.rebuild() }
            )
        } else {
            subProjectAdd = WorkspaceSubProjectAddContext(
                workspaceRootURL: directoryURL,
                onAdded: { _ in model.rebuild() }
            )
            subProjectRename = nil
            subProjectRemove = nil
        }
        let target = WorkspaceProjectMenuTarget(
            url: directoryURL,
            displayName: group.label,
            gitContext: .init(additionalProjects: config.isMultiProject ? config.allProjects : []),
            anchorWindow: anchorWindow,
            subProjectAdd: subProjectAdd,
            subProjectRename: subProjectRename,
            subProjectRemove: subProjectRemove
        )
        WorkspaceProjectAppKitMenuBuilder.appendProjectItems(to: menu, target: target)
        menu.addItem(.separator())
    } else if !group.fullPath.isEmpty {
        let copyRemoteItem = NSMenuItem(
            title: String(localized: "Copy Path"),
            action: #selector(GroupMenuActions.copyGroupPath(_:)),
            keyEquivalent: ""
        )
        copyRemoteItem.target = actions
        copyRemoteItem.representedObject = actions
        copyRemoteItem.setImageIfDesired(systemSymbolName: "doc.on.doc")
        menu.addItem(copyRemoteItem)
        menu.addItem(.separator())
    }

    func add(
        _ title: String,
        _ selector: Selector,
        symbol: String? = nil,
        enabled: Bool = true
    ) {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = actions
        // `target` is weak, so anchor `actions` via the strong `representedObject`
        // to keep it alive for as long as the menu is displayed.
        item.representedObject = actions
        item.isEnabled = enabled
        if let symbol { item.setImageIfDesired(systemSymbolName: symbol) }
        menu.addItem(item)
    }

    add(String(localized: "Close Group"),
        #selector(GroupMenuActions.closeGroup(_:)), symbol: "xmark")
    add(String(localized: "Close Other Groups"),
        #selector(GroupMenuActions.closeOtherGroups(_:)),
        symbol: "xmark", enabled: hasOtherGroups)

    let hasHibernatedInGroup = group.allTabs.contains(where: \.isHibernated)
    let hasSleepableAgentInGroup = group.allTabs.contains { tab in
        !tab.isHibernated
            && !tab.hasDeferredSurfaces
            && AgentSessionActions.binding(for: tab.window.windowController as? TerminalController) != nil
    }
    if hasHibernatedInGroup || hasSleepableAgentInGroup {
        menu.addItem(.separator())
        if hasHibernatedInGroup {
            add(String(localized: "Wake Group Agent Tabs"),
                #selector(GroupMenuActions.wakeGroupTabs(_:)), symbol: "sunrise")
        }
        if hasSleepableAgentInGroup {
            add(String(localized: "Sleep Group Agent Tabs"),
                #selector(GroupMenuActions.sleepGroupTabs(_:)), symbol: "moon.zzz")
        }
    }

    menu.addItem(.separator())

    // Renaming and recoloring are keyed by directory, so the bucket of tabs
    // whose shell hasn't reported a pwd yet can't take part.
    add(String(localized: "Rename Group..."),
        #selector(GroupMenuActions.renameGroup(_:)),
        symbol: "pencil.line", enabled: group.persistenceKey != nil)

    if let persistenceKey = group.persistenceKey {
        let paletteItem = NSMenuItem()
        let hostingView = NSHostingView(rootView: TabColorMenuView(
            title: "Group Color",
            selectedColor: group.customColor,
            onSelect: { color in
                TabGroupCustomizationStore.shared.setColor(color, for: persistenceKey)
            }
        ))
        hostingView.frame.size = hostingView.intrinsicContentSize
        paletteItem.view = hostingView
        menu.addItem(paletteItem)
    }

    return menu
}

/// Holds the closures/targets for a group header's context menu items. As with
/// `TabMenuActions`, NSMenuItem's `target` is weak, so an instance is retained
/// via each item's `representedObject` for the lifetime of the menu.
@MainActor
private final class GroupMenuActions: NSObject {
    private let group: TabGroup
    private weak var model: WindowTabsModel?

    init(group: TabGroup, model: WindowTabsModel) {
        self.group = group
        self.model = model
        super.init()
    }

    private var groupWindows: [NSWindow] {
        group.allTabs.map(\.window)
    }

    private var otherWindows: [NSWindow] {
        let mine = Set(group.allTabs.map(\.id))
        return (model?.tabs ?? []).filter { !mine.contains($0.id) }.map(\.window)
    }

    /// The window a sheet should hang off. Only the selected tab's window is
    /// on screen, so a sheet anchored anywhere else stays hidden until the user
    /// happens to switch to that tab.
    private var sheetAnchor: NSWindow? {
        model?.tabs.first(where: \.isSelected)?.window ?? group.allTabs.first?.window
    }

    @objc func closeGroup(_ sender: Any?) {
        GroupCloseActions.close(
            groupWindows,
            anchor: sheetAnchor,
            messageText: String(localized: "Close Group?"),
            informativeText: String(localized: "At least one tab in this group still has a running process. If you close the group the process will be killed."),
            actionName: String(localized: "Close Group"))
    }

    @objc func closeOtherGroups(_ sender: Any?) {
        GroupCloseActions.close(
            otherWindows,
            anchor: sheetAnchor,
            messageText: String(localized: "Close Other Groups?"),
            informativeText: String(localized: "At least one tab in another group still has a running process. If you close the other groups the process will be killed."),
            actionName: String(localized: "Close Other Groups"))
    }

    @objc func copyGroupPath(_ sender: Any?) {
        guard !group.fullPath.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(group.fullPath, forType: .string)
    }

    @objc func wakeGroupTabs(_ sender: Any?) {
        for tab in group.allTabs where tab.isHibernated {
            (tab.window.windowController as? TerminalController)?.wakeHibernatedTab()
        }
        AgentHibernationController.shared.refreshHibernatedCount()
        model?.rebuild()
    }

    @objc func sleepGroupTabs(_ sender: Any?) {
        for tab in group.allTabs where !tab.isHibernated && !tab.hasDeferredSurfaces {
            guard let ctrl = tab.window.windowController as? TerminalController,
                  AgentSessionActions.binding(for: ctrl) != nil else { continue }
            _ = AgentHibernationController.shared.hibernateIfEligible(
                controller: ctrl,
                manual: true
            )
        }
        model?.rebuild()
    }

    @objc func renameGroup(_ sender: Any?) {
        guard let persistenceKey = group.persistenceKey else { return }
        promptGroupName(
            key: persistenceKey,
            prefill: group.label,
            attachedTo: sheetAnchor)
    }
}

/// Closes a set of rail tabs as one action, confirming once up front when any
/// of them still has a running process.
@MainActor
private enum GroupCloseActions {
    static func close(
        _ windows: [NSWindow],
        anchor: NSWindow?,
        messageText: String,
        informativeText: String,
        actionName: String
    ) {
        let controllers = windows.compactMap { $0.windowController as? TerminalController }
        guard !controllers.isEmpty else { return }

        let needsConfirm = controllers.contains { controller in
            controller.surfaceTree.contains(where: { $0.needsConfirmQuit })
        }
        guard needsConfirm,
              let anchorController = anchor?.windowController as? BaseTerminalController
        else {
            closeImmediately(controllers, actionName: actionName)
            return
        }

        anchorController.confirmClose(
            messageText: messageText,
            informativeText: informativeText
        ) {
            closeImmediately(controllers, actionName: actionName)
        }
    }

    private static func closeImmediately(
        _ controllers: [TerminalController],
        actionName: String
    ) {
        // One undo grouping, so a single undo brings the whole group back.
        let undoManager = controllers.first?.undoManager
        undoManager?.beginUndoGrouping()
        defer { undoManager?.endUndoGrouping() }

        for controller in controllers {
            // Redo is driven by the grouping, not by whichever tab closed last.
            controller.closeTabImmediately(registerRedo: false)
        }

        undoManager?.setActionName(actionName)
    }
}

/// Prompts for a directory group's display name, mirroring the tab rename
/// sheet. A blank name clears the override so the directory's own name returns.
@MainActor
private func promptGroupName(key: String, prefill: String, attachedTo window: NSWindow?) {
    guard let window else { return }

    let alert = NSAlert()
    alert.messageText = String(localized: "Rename Group")
    alert.informativeText = String(localized: "Leave blank to restore the directory name.")
    alert.alertStyle = .informational

    let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 250, height: 24))
    textField.stringValue = prefill
    alert.accessoryView = textField

    alert.addButton(withTitle: String(localized: "OK"))
    alert.addButton(withTitle: String(localized: "Cancel"))

    alert.window.initialFirstResponder = textField

    alert.beginSheetModal(for: window) { response in
        guard response == .alertFirstButtonReturn else { return }
        TabGroupCustomizationStore.shared.setName(textField.stringValue, for: key)
    }
    DispatchQueue.main.async {
        alert.window.makeFirstResponder(textField)
        textField.selectText(nil)
    }
}

/// A transparent overlay that surfaces an AppKit context menu on right-click
/// (or Control-click) while letting all other mouse events fall through to the
/// SwiftUI content beneath it (so tab selection and the close button keep
/// working).
struct TabContextMenuHost: NSViewRepresentable {
    let makeMenu: @MainActor () -> NSMenu

    func makeNSView(context: Context) -> NSView {
        let view = HostView()
        view.makeMenu = makeMenu
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? HostView)?.makeMenu = makeMenu
    }

    final class HostView: NSView {
        var makeMenu: (@MainActor () -> NSMenu)?

        override func menu(for event: NSEvent) -> NSMenu? {
            TabHoverDetailController.shared.dismiss()
            return makeMenu?()
        }

        // Only claim context-click events; stay transparent to everything else
        // so left-clicks reach the SwiftUI row below this overlay.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            switch event.type {
            case .rightMouseDown, .rightMouseUp:
                return self
            case .leftMouseDown, .leftMouseUp, .leftMouseDragged:
                return event.modifierFlags.contains(.control) ? self : nil
            default:
                return nil
            }
        }
    }
}
