#if os(macOS)
import AppKit
import AdeckHUD
import Combine
import SwiftUI

/// Observable bridge and canonical model controller for the single shared Right
/// Sidebar instance owned by a `TabGroupChromeCoordinator`.
///
/// Owns the tab-group's single `AgentHistorySidebarModel`, `HistorySidebarModel`,
/// and `RightSidebarProjectModels` and retargets them synchronously whenever the
/// active tab, focused surface, directory, module, or expansion state changes —
/// removing all reliance on SwiftUI `.onChange` delivery across `NSHostingView`
/// reparenting.
@MainActor
final class SharedRightSidebarState: ObservableObject {
    private(set) var selectedModule: SidebarModule = .agent
    private(set) var presentationMode: RightSidebarPresentationMode = .terminal
    private(set) var botConversationID: String?
    private(set) var isExpanded: Bool = true
    private(set) var surfaceID: UUID?
    private(set) var rootURL: URL?
    private(set) var target: WorkspaceTarget?
    private(set) var syncRevision: UInt64 = 0
    var surface: Ghostty.SurfaceView?

    private var botSelectedModule: SidebarModule?

    let historyModel = HistorySidebarModel()
    let agentHistoryModel = AgentHistorySidebarModel()
    let projectModels = RightSidebarProjectModels(
        initialTarget: nil,
        initialModule: .agent,
        isExpanded: false
    )

    weak var activeController: TerminalController?

    private var surfaceCancellables: Set<AnyCancellable> = []
    private var botWorkspaceCancellables: Set<AnyCancellable> = []
    private var observedSurfaceID: UUID?
    private var observedBotConversationID: String?
    private var surfaceTargetCoalescer = BoundedEventCoalescer(
        delay: .milliseconds(100),
        maximumDelay: .milliseconds(500)
    )

    init() {
        historyModel.resolveFocusedSurface = resolveFocusedSurface
        agentHistoryModel.resolveFocusedSurface = resolveFocusedSurface
    }

    var effectiveSelectedModule: SidebarModule {
        Self.resolveEffectiveModule(
            mode: presentationMode,
            terminalModule: selectedModule,
            botModule: botSelectedModule,
            order: RightSidebarOrder.shared
        )
    }

    static func resolveEffectiveModule(
        mode: RightSidebarPresentationMode,
        terminalModule: SidebarModule,
        botModule: SidebarModule?,
        order: RightSidebarOrder
    ) -> SidebarModule {
        switch mode {
        case .terminal:
            return terminalModule
        case .bot:
            if let botModule, mode.supports(botModule) {
                return botModule
            }
            if mode.supports(terminalModule) {
                return terminalModule
            }
            return order.fallbackModule(for: .bot)
        }
    }

    var resolveFocusedSurface: () -> Ghostty.SurfaceView? {
        { [weak self] in
            guard let controller = self?.activeController else { return nil }
            if let fr = controller.surfaceTree.first(where: { $0.isFirstResponder }) {
                return fr
            }
            return controller.focusedSurface
        }
    }

    var openDirectoryInTerminal: (URL, FileTreeTerminalAction) -> Void {
        { [weak self] url, action in
            self?.activeController?.openFileTreeDirectory(url, action: action)
        }
    }

    func update(
        controller: TerminalController,
        surface: Ghostty.SurfaceView?,
        rootURL: URL?,
        selectedModuleOverride: SidebarModule? = nil,
        isExpandedOverride: Bool? = nil,
        presentationMode: RightSidebarPresentationMode = .terminal,
        botConversationID: String? = nil,
        forceBump: Bool = false,
        useExplicitRootURL: Bool = false
    ) {
        activeController = controller
        let nextTerminalModule = selectedModuleOverride ?? controller.rightSidebarSelectedModule
        let nextExpanded = isExpandedOverride ?? controller.rightSidebarIsExpanded
        let nextBotConvID = presentationMode == .bot ? botConversationID : nil
        let previousEffectiveModule = effectiveSelectedModule
        let nextEffectiveModule = Self.resolveEffectiveModule(
            mode: presentationMode,
            terminalModule: nextTerminalModule,
            botModule: botSelectedModule,
            order: RightSidebarOrder.shared
        )

        // Fast path: when the right sidebar is collapsed both before and after
        // the switch, the collapsed strip never displays workspace content,
        // though it still reflects presentation mode (4 tabs in Terminal vs
        // File Tree & Changes in Bot) and active selection.
        if !isExpanded && !nextExpanded {
            rebindSurfaceObservers(to: nil)
            rebindBotWorkspaceObservers(for: nil)
            guard selectedModule != nextTerminalModule
                || self.presentationMode != presentationMode
                || self.botConversationID != nextBotConvID else { return }
            objectWillChange.send()
            selectedModule = nextTerminalModule
            self.presentationMode = presentationMode
            self.botConversationID = nextBotConvID
            return
        }

        let resolvedTarget: WorkspaceTarget? = {
            if presentationMode == .bot {
                return rootURL.map(WorkspaceTarget.local)
            }
            if let surface, case .remote = surface.sshConnectionState {
                return WorkspaceTargetResolver.resolve(for: surface, preferredLogical: rootURL?.path)
            }
            if useExplicitRootURL, let rootURL {
                return .local(rootURL)
            }
            return WorkspaceTargetResolver.canonicalTarget(
                for: surface,
                deferredWorkingDirectory: controller.deferredWorkingDirectory,
                preferredLogical: rootURL?.path
            ) ?? rootURL.map(WorkspaceTarget.local)
        }()
        let resolvedRootURL = resolvedTarget?.localURL ?? rootURL
        let nextSurface: Ghostty.SurfaceView? = presentationMode == .bot ? nil : surface
        let nextSurfaceID = nextSurface?.id

        let modeChanged = self.presentationMode != presentationMode
        let moduleChanged = previousEffectiveModule != nextEffectiveModule
        let stateChanged = forceBump
            || modeChanged
            || moduleChanged
            || selectedModule != nextTerminalModule
            || self.botConversationID != nextBotConvID
            || isExpanded != nextExpanded
            || surfaceID != nextSurfaceID
            || self.rootURL != resolvedRootURL
            || self.target != resolvedTarget
            || self.surface !== nextSurface

        let activeModelNeedsSync: Bool = {
            guard nextExpanded else { return false }
            switch nextEffectiveModule {
            case .agent:
                return agentHistoryModel.directoryURL != resolvedTarget?.localURL
                    || agentHistoryModel.remoteEndpoint != resolvedTarget?.remoteEndpoint
            case .changes, .fileTree, .history:
                return false
            }
        }()

        guard stateChanged || activeModelNeedsSync else { return }

        if stateChanged {
            objectWillChange.send()
            selectedModule = nextTerminalModule
            self.presentationMode = presentationMode
            self.botConversationID = nextBotConvID
            isExpanded = nextExpanded
            surfaceID = nextSurfaceID
            self.rootURL = resolvedRootURL
            self.target = resolvedTarget
            self.surface = nextSurface
            syncRevision &+= 1
        }

        if nextExpanded {
            if presentationMode == .bot {
                rebindSurfaceObservers(to: nil)
                rebindBotWorkspaceObservers(for: nextBotConvID)
            } else {
                rebindBotWorkspaceObservers(for: nil)
                rebindSurfaceObservers(to: nextSurface)
            }
            syncActiveModule(explicitRefreshFor: (moduleChanged || modeChanged) ? nextEffectiveModule : nil)
        } else {
            rebindSurfaceObservers(to: nil)
            rebindBotWorkspaceObservers(for: nil)
        }
    }

    func setSelectedModule(_ module: SidebarModule) {
        guard presentationMode.supports(module) else { return }
        switch presentationMode {
        case .bot:
            guard effectiveSelectedModule != module || botSelectedModule != module else { return }
            objectWillChange.send()
            botSelectedModule = module
            if isExpanded {
                syncActiveModule(explicitRefreshFor: module)
            }
        case .terminal:
            guard selectedModule != module else { return }
            objectWillChange.send()
            selectedModule = module
            activeController?.rightSidebarSelectedModule = module
            if isExpanded {
                syncActiveModule(explicitRefreshFor: module)
            }
        }
    }

    func teardown() {
        rebindSurfaceObservers(to: nil)
        rebindBotWorkspaceObservers(for: nil)
        activeController = nil
        surface = nil
        surfaceID = nil
        rootURL = nil
        target = nil
        botConversationID = nil
    }

    private func syncActiveModule(explicitRefreshFor moduleOverride: SidebarModule? = nil) {
        guard isExpanded else { return }
        let module = moduleOverride ?? effectiveSelectedModule
        let activeSurface = presentationMode == .bot ? nil : (resolveFocusedSurface() ?? surface)

        switch module {
        case .agent:
            agentHistoryModel.resolveFocusedSurface = resolveFocusedSurface
            agentHistoryModel.retarget(surface: activeSurface, target: target)
        case .changes:
            projectModels.updateChanges(for: target)
            if moduleOverride == .changes, isActiveWindowVisible(for: surface) || presentationMode == .bot {
                projectModels.changes.refresh()
            }
        case .fileTree:
            projectModels.updateFileTreeAndChanges(for: target)
            if moduleOverride == .fileTree,
               isActiveWindowVisible(for: surface),
               target?.isRemote == true {
                projectModels.fileTree.refreshAll()
            }
        case .history:
            historyModel.resolveFocusedSurface = resolveFocusedSurface
            historyModel.bind(to: activeSurface)
            if moduleOverride == .history {
                historyModel.resyncToFocusedSurface()
            }
        }
    }

    private func rebindBotWorkspaceObservers(for conversationID: String?) {
        if observedBotConversationID == conversationID,
           (conversationID == nil) == botWorkspaceCancellables.isEmpty {
            return
        }
        botWorkspaceCancellables.removeAll()
        observedBotConversationID = conversationID
        guard let conversationID else { return }

        let store = AdeckDaemonStore.shared
        let reconcile: @MainActor () -> Void = { [weak self] in
            guard let self,
                  self.isExpanded,
                  self.presentationMode == .bot,
                  self.botConversationID == conversationID else { return }
            let nextRoot = store.resolvedWorkspaceURL(forConversationID: conversationID)
            let nextTarget = WorkspaceTarget.local(nextRoot)
            guard self.rootURL != nextRoot || self.target != nextTarget else { return }
            self.objectWillChange.send()
            self.rootURL = nextRoot
            self.target = nextTarget
            self.syncRevision &+= 1
            self.syncActiveModule(explicitRefreshFor: self.effectiveSelectedModule)
        }

        store.$sessions
            .dropFirst()
            .sink { _ in reconcile() }
            .store(in: &botWorkspaceCancellables)
        store.$bots
            .dropFirst()
            .sink { _ in reconcile() }
            .store(in: &botWorkspaceCancellables)
        store.$snapshot
            .dropFirst()
            .sink { _ in reconcile() }
            .store(in: &botWorkspaceCancellables)
    }

    private func isActiveWindowVisible(for targetSurface: Ghostty.SurfaceView?) -> Bool {
        targetSurface?.window?.occlusionState.contains(.visible) == true
            && targetSurface?.window?.isMiniaturized == false
    }

    private func rebindSurfaceObservers(to nextSurface: Ghostty.SurfaceView?) {
        let nextID = nextSurface?.id
        if nextID == observedSurfaceID, (nextSurface == nil) == surfaceCancellables.isEmpty {
            return
        }
        surfaceTargetCoalescer.cancel()
        surfaceCancellables.removeAll()
        observedSurfaceID = nextID
        guard let surface = nextSurface else { return }

        surface.$pwd
            .dropFirst()
            .sink { [weak self, weak surface] _ in
                guard let self, let surface else { return }
                self.scheduleActiveSurfaceTargetReconcile(for: surface)
            }
            .store(in: &surfaceCancellables)

        surface.$remotePwd
            .dropFirst()
            .sink { [weak self, weak surface] _ in
                guard let self, let surface else { return }
                self.scheduleActiveSurfaceTargetReconcile(for: surface)
            }
            .store(in: &surfaceCancellables)

        let center = NotificationCenter.default
        let trackedNames: [Notification.Name] = [
            .ghosttySurfaceWorkingDirectory,
            .ghosttySurfaceRemoteWorkingDirectory,
            .ghosttyCommandDidFinish,
            Notification.Name.agentSessionStateDidChange,
        ]
        for name in trackedNames {
            center.publisher(for: name)
                .sink { [weak self, weak surface] note in
                    guard let self, let surface,
                          Self.notificationBelongsToSurface(note, surface: surface) else { return }
                    if name == .ghosttyCommandDidFinish,
                       self.isExpanded,
                       self.target?.isRemote == true,
                       self.surface === surface {
                        if self.selectedModule == .fileTree, self.projectModels.fileTree.isActive {
                            self.projectModels.fileTree.refreshAll()
                        }
                        if self.selectedModule == .changes, self.projectModels.changes.isObserving {
                            self.projectModels.changes.refresh()
                        }
                    }
                    self.scheduleActiveSurfaceTargetReconcile(for: surface)
                }
                .store(in: &surfaceCancellables)
        }
    }

    private func scheduleActiveSurfaceTargetReconcile(for expectedSurface: Ghostty.SurfaceView) {
        surfaceTargetCoalescer.submit { [weak self, weak expectedSurface] in
            guard let self, let expectedSurface,
                  self.isExpanded,
                  self.surface === expectedSurface else { return }
            let nextTarget = WorkspaceTargetResolver.canonicalTarget(
                for: expectedSurface,
                deferredWorkingDirectory: self.activeController?.deferredWorkingDirectory,
                preferredLogical: self.rootURL?.path
            )
            let nextRootURL = nextTarget?.localURL
            guard nextTarget != self.target || nextRootURL != self.rootURL else { return }
            self.objectWillChange.send()
            self.target = nextTarget
            self.rootURL = nextRootURL
            self.syncRevision &+= 1
            self.syncActiveModule()
        }
    }

    private static func notificationBelongsToSurface(
        _ note: Notification,
        surface: Ghostty.SurfaceView
    ) -> Bool {
        if let posted = note.object as? Ghostty.SurfaceView { return posted === surface }
        if let postedID = note.object as? String { return postedID == surface.id.uuidString }
        if let surfaceIDs = note.userInfo?[Notification.Name.agentSessionSurfaceIDsKey] as? [String] {
            return surfaceIDs.contains(surface.id.uuidString)
        }
        let keys = [Notification.Name.SurfaceIDKey, "surfaceId", "surfaceID"]
        return keys.contains { note.userInfo?[$0] as? String == surface.id.uuidString }
    }
}

/// Hosts the single shared right sidebar view inside `TabGroupChromeCoordinator`.
struct SharedRightSidebarRootView: View {
    @ObservedObject var state: SharedRightSidebarState

    var body: some View {
        SharedRightSidebarContentView(state: state)
            .environment(\.adeckAutoFocusReassertsOnReappear, false)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.ultraThinMaterial, ignoresSafeAreaEdges: [])
            .background(
                LinearGradient(
                    colors: [
                        AdeckHighlight.accent.opacity(0.035),
                        Color.clear,
                        Color.black.opacity(0.025),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                ignoresSafeAreaEdges: []
            )
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Right sidebar")
    }
}

/// Hosts the single shared left vertical tab rail view inside `TabGroupChromeCoordinator`
/// (replaced in Phase 2 by pure AppKit `VerticalTabRailViewController`).
struct SharedLeftRailRootView: View {
    let model: WindowTabsModel
    let ghostty: Ghostty.App
    @ObservedObject var chromeState: SharedLeftRailState

    var body: some View {
        VerticalTabRailContentHost(
            model: model,
            ghostty: ghostty,
            topInset: chromeState.topInset,
            isExpanded: chromeState.isExpanded
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial, ignoresSafeAreaEdges: [])
        .background(
            LinearGradient(
                colors: [
                    AdeckHighlight.accent.opacity(0.035),
                    Color(nsColor: .underPageBackgroundColor),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            ignoresSafeAreaEdges: []
        )
    }
}

@MainActor
final class SharedLeftRailState: ObservableObject {
    @Published var topInset: CGFloat = 0
    @Published var isExpanded: Bool = LeftSidebarVisibility.shared.isExpanded
}

/// Observable state driving the single warm AdeckDaemon inline session view per tab group.
@MainActor
final class SharedAdeckDaemonHostState: ObservableObject {
    @Published var conversationID: String?
    @Published var isVisible: Bool = false
    @Published var anchorWindow: NSWindow?
    @Published var hiddenTitlebarTopInset: CGFloat = 0
    @Published var dividerColor: Color = .clear
}

struct SharedAdeckDaemonHostRootView: View {
    @ObservedObject var state: SharedAdeckDaemonHostState
    let ghostty: Ghostty.App

    var body: some View {
        if let conversationID = state.conversationID {
            AdeckDaemonInlineSessionView(
                conversationID: conversationID,
                isVisible: state.isVisible,
                ghostty: ghostty,
                anchorWindow: state.anchorWindow,
                hiddenTitlebarTopInset: state.hiddenTitlebarTopInset,
                dividerColor: state.dividerColor
            )
            .environment(\.adeckAutoFocusReassertsOnReappear, false)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Color.clear
        }
    }
}

/// Owns a SINGLE set of window-chrome views (left rail, right sidebar, and warm
/// AdeckDaemon inline session view) per native `NSWindowTabGroup` and reparents
/// them synchronously into whichever tab window is active.
///
/// This eliminates O(N) duplicate SwiftUI view trees, duplicate sidebar models,
/// background AttributeGraph invalidation storms, and left-rail scroll jumps
/// across tab switches.
@MainActor
final class TabGroupChromeCoordinator {
    private(set) weak var tabGroup: NSWindowTabGroup?
    private weak var ghostty: Ghostty.App?
    private var members: [ObjectIdentifier: WeakWindowBox] = [:]

    private(set) weak var activeWindow: NSWindow?
    private(set) weak var activeHostView: TerminalWorkspaceHostView?

    /// Shared pure AppKit virtualized left rail view (1 per tab group).
    private var sharedRailModel: WindowTabsModel?
    private var leftRailAppKitView: VerticalTabRailAppKitView?

    /// Shared right sidebar view (1 per tab group).
    let rightSidebarState = SharedRightSidebarState()
    private var rightSidebarView: NSView?

    /// Shared warm AdeckDaemon inline session view (1 per tab group, lazily created).
    let adeckDaemonState = SharedAdeckDaemonHostState()
    private var adeckDaemonView: NSView?

    /// Shared titlebar controls (1 left sidebar toggle + 1 right status/sidebar
    /// cluster per tab group) reparented across tab switches instead of tearing
    /// down and re-allocating SwiftUI `NSHostingView`s on every click.
    private let sharedTitlebarViewModel = TerminalWindow.ViewModel()
    private var leftTitlebarHostingView: NSView?
    private var rightTitlebarHostingView: NSView?
    private var titlebarWidthCancellable: AnyCancellable?
    private var activeShowsLeftRail: Bool?
    private var activeTopInset: CGFloat?
    private var activeRightExpanded: Bool?

    private var visibilityCancellable: AnyCancellable?
    private var tabsDidChangeObserver: NSObjectProtocol?
    private var visitHistory: [WeakWindowBox] = []
    /// Set when the currently active tab detaches (e.g. closing the selected tab
    /// in default close order) while sibling tabs remain, so the surviving tab
    /// promoted by AppKit receives explicit tab-switch terminal focus even though
    /// `activeWindow` was already cleared during `windowWillClose`.
    private var pendingTabSwitchFocusAfterActiveDetach = false

    private final class WeakWindowBox {
        weak var window: NSWindow?
        init(_ window: NSWindow) { self.window = window }
    }

    /// Number of reparent operations performed (exposed for unit testing).
    private(set) var reparentCount: Int = 0

    init(window: NSWindow, tabGroup: NSWindowTabGroup?, ghostty: Ghostty.App) {
        self.tabGroup = tabGroup
        self.ghostty = ghostty
        self.members[ObjectIdentifier(window)] = WeakWindowBox(window)
        self.visitHistory = [WeakWindowBox(window)]
        self.visibilityCancellable = LeftSidebarVisibility.shared.$isExpanded
            .removeDuplicates()
            .sink { [weak self] expanded in
                guard let self else { return }
                if let window = self.activeWindow, let controller = self.rightSidebarState.activeController {
                    let topInset: CGFloat = controller.ghostty.config.macosTitlebarStyle == .hidden ? 28 : 0
                    self.leftRailAppKitView?.configure(topInset: topInset, isExpanded: expanded, anchorWindow: window)
                }
                self.activeHostView?.needsLayout = true
            }
        self.titlebarWidthCancellable = sharedTitlebarViewModel.$rightTitlebarControlsWidth
            .removeDuplicates()
            .sink { [weak self] width in
                guard let self, let activeWindow = self.activeWindow as? TerminalWindow else { return }
                if abs(activeWindow.titlebarViewModel.rightTitlebarControlsWidth - width) >= 0.5 {
                    activeWindow.titlebarViewModel.rightTitlebarControlsWidth = width
                }
            }
        self.tabsDidChangeObserver = NotificationCenter.default.addObserver(
            forName: .ghosttyTabsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let postedGroup = notification.object as? NSWindowTabGroup
            MainActor.assumeIsolated {
                guard let self, let group = self.tabGroup else { return }
                if let postedGroup, postedGroup !== group { return }
                guard let selected = group.selectedWindow,
                      selected !== self.activeWindow,
                      let controller = selected.windowController as? TerminalController,
                      let hostView = controller.workspaceHostView else { return }
                self.activate(controller: controller, window: selected, hostView: hostView)
            }
        }
    }

    var isEmpty: Bool {
        pruneReleasedMembers()
        return members.isEmpty
    }

    var currentLeftRailView: NSView? { leftRailAppKitView }
    var currentRightSidebarView: NSView? { rightSidebarView }
    var currentAdeckDaemonView: NSView? { adeckDaemonView }
    var currentLeftTitlebarView: NSView? { leftTitlebarHostingView }
    var currentRightTitlebarView: NSView? { rightTitlebarHostingView }

    func attach(window: NSWindow, tabGroup: NSWindowTabGroup?) {
        if let tabGroup, self.tabGroup == nil {
            self.tabGroup = tabGroup
        }
        members[ObjectIdentifier(window)] = WeakWindowBox(window)
    }

    func detach(window: NSWindow) {
        let id = ObjectIdentifier(window)
        let wasActiveWindow = activeWindow === window
        members.removeValue(forKey: id)
        visitHistory.removeAll { $0.window == nil || $0.window === window }
        if wasActiveWindow {
            leftRailAppKitView?.removeFromSuperview()
            rightSidebarView?.removeFromSuperview()
            adeckDaemonView?.removeFromSuperview()
            leftTitlebarHostingView?.removeFromSuperview()
            rightTitlebarHostingView?.removeFromSuperview()
            activeWindow = nil
            activeHostView = nil
            activeShowsLeftRail = nil
            activeTopInset = nil
            activeRightExpanded = nil
            rightSidebarState.activeController = nil
            if adeckDaemonState.anchorWindow === window {
                adeckDaemonState.anchorWindow = nil
            }
        }
        pruneReleasedMembers()
        if members.isEmpty, let group = tabGroup {
            for sibling in group.windows where sibling !== window && sibling.contentView != nil {
                members[ObjectIdentifier(sibling)] = WeakWindowBox(sibling)
            }
        }
        if wasActiveWindow {
            pendingTabSwitchFocusAfterActiveDetach = !members.isEmpty
        }
        if members.isEmpty {
            teardown()
        }
    }

    func teardown() {
        if let tabsDidChangeObserver {
            NotificationCenter.default.removeObserver(tabsDidChangeObserver)
            self.tabsDidChangeObserver = nil
        }
        visibilityCancellable?.cancel()
        visibilityCancellable = nil
        titlebarWidthCancellable?.cancel()
        titlebarWidthCancellable = nil
        leftRailAppKitView?.teardown()
        leftRailAppKitView?.removeFromSuperview()
        rightSidebarView?.removeFromSuperview()
        adeckDaemonView?.removeFromSuperview()
        leftTitlebarHostingView?.removeFromSuperview()
        rightTitlebarHostingView?.removeFromSuperview()
        leftRailAppKitView = nil
        rightSidebarView = nil
        adeckDaemonView = nil
        leftTitlebarHostingView = nil
        rightTitlebarHostingView = nil
        sharedRailModel?.detachObservers()
        sharedRailModel = nil
        rightSidebarState.teardown()
        adeckDaemonState.conversationID = nil
        adeckDaemonState.anchorWindow = nil
        activeWindow = nil
        activeHostView = nil
        activeShowsLeftRail = nil
        activeTopInset = nil
        activeRightExpanded = nil
        members.removeAll()
        visitHistory.removeAll()
        tabGroup = nil
    }

    private func recordVisit(window: NSWindow) {
        visitHistory.removeAll { $0.window == nil || $0.window === window }
        visitHistory.append(WeakWindowBox(window))
    }

    /// Returns the most recently visited sibling window still present in `tabGroup`
    /// (excluding `closingWindow`), used when `TabCloseReturnOrder.lastVisited` is active.
    func mostRecentlyVisitedSibling(
        excluding closingWindow: NSWindow,
        in tabGroup: NSWindowTabGroup
    ) -> NSWindow? {
        visitHistory.removeAll { $0.window == nil }
        let liveWindows = tabGroup.windows
        for box in visitHistory.reversed() {
            guard let candidate = box.window,
                  candidate !== closingWindow,
                  liveWindows.contains(where: { $0 === candidate }) else {
                continue
            }
            return candidate
        }
        return nil
    }

    /// True when this coordinator owns shared titlebar controls for `window`,
    /// preventing per-window SwiftUI titlebar teardown/recreation on tab switches.
    func managesTitlebarControls(for window: TerminalWindow) -> Bool {
        window.styleMask.contains(.titled)
            && members[ObjectIdentifier(window)] != nil
    }

    /// Syncs active window main/quota state into the shared titlebar
    /// controls and ensures they are mounted in `window`'s titlebar container when active.
    func syncTitlebarControls(
        for window: TerminalWindow,
        isMainWindow: Bool,
        focusedQuotaProvider: QuotaProviderID?,
        showsLeftSidebarButton: Bool
    ) {
        guard activeWindow === window else { return }
        if sharedTitlebarViewModel.isMainWindow != isMainWindow {
            sharedTitlebarViewModel.isMainWindow = isMainWindow
        }
        if sharedTitlebarViewModel.focusedQuotaProvider != focusedQuotaProvider {
            sharedTitlebarViewModel.focusedQuotaProvider = focusedQuotaProvider
        }
        mountSharedTitlebarControls(in: window, showsLeftSidebarButton: showsLeftSidebarButton)
    }

    private func mountSharedTitlebarControls(
        in window: TerminalWindow,
        showsLeftSidebarButton: Bool
    ) {
        guard window.styleMask.contains(.titled),
              !window.isHiddenBackgroundTab,
              let titlebarContainer = window.titlebarContainer else {
            return
        }

        if showsLeftSidebarButton {
            let leftView = ensureLeftTitlebarView()
            if leftView.superview !== titlebarContainer {
                leftView.removeFromSuperview()
                titlebarContainer.addSubview(leftView)
                NSLayoutConstraint.activate([
                    leftView.topAnchor.constraint(equalTo: titlebarContainer.topAnchor, constant: 6),
                    leftView.leadingAnchor.constraint(equalTo: titlebarContainer.leadingAnchor, constant: 88),
                ])
            }
        } else {
            leftTitlebarHostingView?.removeFromSuperview()
        }

        let rightView = ensureRightTitlebarView()
        if rightView.superview !== titlebarContainer {
            rightView.removeFromSuperview()
            titlebarContainer.addSubview(rightView)
            NSLayoutConstraint.activate([
                rightView.topAnchor.constraint(equalTo: titlebarContainer.topAnchor, constant: 6),
                rightView.trailingAnchor.constraint(equalTo: titlebarContainer.trailingAnchor, constant: -10),
            ])
        }

        let measuredWidth = sharedTitlebarViewModel.rightTitlebarControlsWidth
        if measuredWidth > 0,
           abs(window.titlebarViewModel.rightTitlebarControlsWidth - measuredWidth) >= 0.5 {
            window.titlebarViewModel.rightTitlebarControlsWidth = measuredWidth
        }
        window.refreshCenteredTitleInsets()
    }

    private func ensureLeftTitlebarView() -> NSView {
        if let existing = leftTitlebarHostingView {
            return existing
        }
        let view = NonDraggableHostingView(rootView: TerminalWindow.LeftTitlebarControl(
            viewModel: sharedTitlebarViewModel,
            visibility: .shared,
            action: {
                withAnimation(.easeInOut(duration: 0.16)) {
                    LeftSidebarVisibility.shared.toggle()
                }
            }
        ))
        view.onLayout = { [weak self] in
            (self?.activeWindow as? TerminalWindow)?.refreshCenteredTitleInsets()
        }
        view.translatesAutoresizingMaskIntoConstraints = false
        leftTitlebarHostingView = view
        return view
    }

    private func ensureRightTitlebarView() -> NSView {
        if let existing = rightTitlebarHostingView {
            return existing
        }
        let view = NonDraggableHostingView(rootView: TerminalWindow.RightTitlebarControls(
            viewModel: sharedTitlebarViewModel,
            visibility: .shared,
            sidebarAction: {
                withAnimation(.easeInOut(duration: 0.16)) {
                    RightSidebarVisibility.shared.toggle()
                }
            }
        ))
        view.sizingOptions = [.intrinsicContentSize]
        view.onLayout = { [weak self] in
            (self?.activeWindow as? TerminalWindow)?.refreshCenteredTitleInsets()
        }
        view.translatesAutoresizingMaskIntoConstraints = false
        rightTitlebarHostingView = view
        return view
    }

    /// Reparents the group's single shared left rail, right sidebar, titlebar
    /// controls, and (when active) AdeckDaemon inline session view into `hostView`.
    /// Runs in < 0.2ms with zero SwiftUI view tree recreation.
    func activate(
        controller: TerminalController,
        window: NSWindow,
        hostView: TerminalWorkspaceHostView
    ) {
        let clock = ContinuousClock()
        let start = clock.now

        attach(window: window, tabGroup: window.tabGroup)
        recordVisit(window: window)
        let config = controller.ghostty.config
        let showsLeftRail = config.macosWindowTabs == .left
        let topInset: CGFloat = config.macosTitlebarStyle == .hidden ? 28 : 0
        let rightExpanded = controller.rightSidebarIsExpanded

        let windowChanged = activeWindow !== window || activeHostView !== hostView
        if !windowChanged,
           activeShowsLeftRail == showsLeftRail,
           activeTopInset == topInset,
           activeRightExpanded == rightExpanded,
           (!showsLeftRail || leftRailAppKitView?.superview === hostView.leadingRailSlot),
           rightSidebarView?.superview === hostView.trailingSidebarSlot {
            // Already activated on this exact window & host view (e.g., redundant
            // `windowDidBecomeKey` / `windowDidBecomeMain` right after `select(_:)`).
            if let terminalWindow = window as? TerminalWindow {
                mountSharedTitlebarControls(in: terminalWindow, showsLeftSidebarButton: showsLeftRail)
            }
            if rightExpanded {
                // Zero-cost when unchanged (`guard changed else { return }`),
                // while catching surfaces/directories that materialized after
                // the initial pre-key `activate` call.
                syncRightSidebarState(
                    controller: controller,
                    window: window,
                    hostView: hostView
                )
            }
            return
        }

        // Update activeWindow/activeHostView before reparenting so visibility
        // observers inside the shared Left/Right sidebars immediately recognize
        // the destination window as active instead of tearing down scans/watchers.
        let previousActiveWindow = activeWindow
        activeWindow = window
        activeHostView = hostView

        // Switching between sibling tabs in the same tab group (including native
        // horizontal tab bar clicks, Window menu selection, and closing the
        // active tab in default order) should transfer keyboard focus straight
        // onto the destination terminal, whereas passive app reactivation
        // (`previousActiveWindow === window`) preserves input focus.
        let switchedFromClosedActiveTab = pendingTabSwitchFocusAfterActiveDetach && windowChanged
        if windowChanged {
            pendingTabSwitchFocusAfterActiveDetach = false
        }
        let switchedFromSiblingInGroup = previousActiveWindow != nil
            && previousActiveWindow !== window
            && previousActiveWindow?.tabGroup != nil
            && previousActiveWindow?.tabGroup === window.tabGroup
        if switchedFromSiblingInGroup || switchedFromClosedActiveTab {
            controller.markPendingExplicitTabSwitchFocus()
        }

        // 1. Left Rail (pure AppKit virtualized NSTableView, 1 per tab group)
        if showsLeftRail {
            let railView = ensureLeftRailView(anchorWindow: window, ghostty: controller.ghostty)
            sharedRailModel?.retargetAnchorWindow(window)
            sharedRailModel?.prepareForPresentation(selectedWindow: window)
            railView.configure(
                topInset: topInset,
                isExpanded: LeftSidebarVisibility.shared.isExpanded,
                anchorWindow: window
            )
            if railView.superview !== hostView.leadingRailSlot {
                mount(railView, filling: hostView.leadingRailSlot)
                reparentCount += 1
            }
        } else {
            leftRailAppKitView?.removeFromSuperview()
        }

        // 2. Right Sidebar (skip surface/rootURL work entirely while collapsed)
        // Mount into the destination window BEFORE updating `rightSidebarState`
        // so SwiftUI does not tear down/cancel the state transition during
        // `removeFromSuperview() -> addSubview()` reparenting.
        let sidebarView = ensureRightSidebarView()
        if sidebarView.superview !== hostView.trailingSidebarSlot {
            mount(sidebarView, filling: hostView.trailingSidebarSlot)
            reparentCount += 1
        }
        let surface = rightExpanded ? hostView.resolvedSidebarSurface : nil
        let rootURL = rightExpanded ? hostView.resolvedSidebarRootURL : nil
        rightSidebarState.update(
            controller: controller,
            surface: surface,
            rootURL: rootURL,
            forceBump: windowChanged
        )

        activeShowsLeftRail = showsLeftRail
        activeTopInset = topInset
        activeRightExpanded = rightExpanded

        // 3. Shared Titlebar Controls (1 pair per tab group; avoids destroying
        // and re-allocating SwiftUI titlebar NSHostingViews on every tab click).
        if let terminalWindow = window as? TerminalWindow {
            sharedTitlebarViewModel.isMainWindow = terminalWindow.isMainWindow || terminalWindow.isKeyWindow
            sharedTitlebarViewModel.focusedQuotaProvider = terminalWindow.titlebarViewModel.focusedQuotaProvider
            mountSharedTitlebarControls(in: terminalWindow, showsLeftSidebarButton: showsLeftRail)
        }

        // 4. Shared AdeckDaemon inline session (only mounted when feature is enabled & active/warm)
        syncAdeckDaemonSlot(controller: controller, window: window, hostView: hostView)

        if windowChanged {
            hostView.needsLayout = true
            let elapsed = start.duration(to: clock.now)
            let ms = Double(elapsed.components.seconds) * 1_000.0
                + Double(elapsed.components.attoseconds) / 1e15
            TabSwitchProfiler.shared.recordChromeReparent(durationMs: ms)
        }
    }

    func syncRightSidebarState(
        controller: TerminalController,
        window: NSWindow,
        hostView: TerminalWorkspaceHostView,
        surfaceOverride: Ghostty.SurfaceView? = nil,
        useSurfaceOverride: Bool = false,
        rootURLOverride: URL? = nil,
        useRootURLOverride: Bool = false,
        selectedModuleOverride: SidebarModule? = nil,
        isExpandedOverride: Bool? = nil
    ) {
        guard activeWindow === window else { return }
        let nextExpanded = isExpandedOverride ?? controller.rightSidebarIsExpanded
        activeRightExpanded = nextExpanded
        if adeckDaemonState.isVisible, let convID = adeckDaemonState.conversationID {
            let botRootURL = nextExpanded
                ? AdeckDaemonStore.shared.resolvedWorkspaceURL(forConversationID: convID)
                : nil
            rightSidebarState.update(
                controller: controller,
                surface: nil,
                rootURL: botRootURL,
                selectedModuleOverride: selectedModuleOverride,
                isExpandedOverride: isExpandedOverride,
                presentationMode: .bot,
                botConversationID: convID,
                useExplicitRootURL: true
            )
            return
        }
        let resolvedSurface = nextExpanded
            ? (useSurfaceOverride ? surfaceOverride : hostView.resolvedSidebarSurface)
            : nil
        let resolvedRootURL: URL? = {
            guard nextExpanded else { return nil }
            if useRootURLOverride {
                return rootURLOverride
            }
            return WorkspaceTargetResolver.canonicalLocalDirectoryURL(
                for: resolvedSurface,
                deferredWorkingDirectory: controller.deferredWorkingDirectory
            )
        }()
        rightSidebarState.update(
            controller: controller,
            surface: resolvedSurface,
            rootURL: resolvedRootURL,
            selectedModuleOverride: selectedModuleOverride,
            isExpandedOverride: isExpandedOverride,
            presentationMode: .terminal,
            botConversationID: nil,
            useExplicitRootURL: useRootURLOverride
        )
    }

    func syncAdeckDaemonSlot(
        controller: TerminalController,
        window: NSWindow,
        hostView: TerminalWorkspaceHostView,
        adeckDaemonEnabledOverride: Bool? = nil,
        presentedByScopeOverride: [String: String]? = nil
    ) {
        // Only the active tab window may mount or toggle the single shared AdeckDaemon
        // inline view. Without this guard, background tabs observing
        // `$presentedConversationByScope` rip `adeckDaemonView` out of the active tab's
        // `adeckDaemonSlot`, leaving the visible workspace completely blank.
        guard activeWindow === window else { return }

        let config = controller.ghostty.config
        let adeckDaemonEnabled = adeckDaemonEnabledOverride ?? ExperimentalFeaturesSettings.shared.adeckDaemonEnabled
        let adeckDaemonFeatureActive = config.macosWindowTabs == .left && adeckDaemonEnabled
        let presentedID: String?
        if adeckDaemonFeatureActive {
            if let presentedByScopeOverride {
                presentedID = AdeckDaemonRailWorkspaceStore.shared.presentedConversationID(
                    for: window,
                    in: presentedByScopeOverride
                )
            } else {
                presentedID = AdeckDaemonRailWorkspaceStore.shared.presentedConversationID(for: window)
            }
        } else {
            presentedID = nil
        }
        let isShowing = presentedID != nil

        if let presentedID {
            adeckDaemonState.conversationID = presentedID
        } else if !adeckDaemonFeatureActive {
            adeckDaemonState.conversationID = nil
        }

        adeckDaemonState.isVisible = isShowing
        adeckDaemonState.anchorWindow = window
        adeckDaemonState.hiddenTitlebarTopInset = config.macosTitlebarStyle == .hidden ? 28 : 0
        adeckDaemonState.dividerColor = config.splitDividerColor

        if adeckDaemonState.conversationID != nil, adeckDaemonFeatureActive {
            let view = ensureAdeckDaemonView(ghostty: controller.ghostty)
            if view.superview !== hostView.adeckDaemonSlot {
                mount(view, filling: hostView.adeckDaemonSlot)
            }
            hostView.setAdeckDaemonOverlayVisible(isShowing)
        } else {
            adeckDaemonView?.removeFromSuperview()
            adeckDaemonView = nil
            hostView.setAdeckDaemonOverlayVisible(false)
        }

        syncRightSidebarState(
            controller: controller,
            window: window,
            hostView: hostView
        )
    }

    private func ensureLeftRailView(anchorWindow: NSWindow, ghostty: Ghostty.App) -> VerticalTabRailAppKitView {
        if let existing = leftRailAppKitView {
            return existing
        }
        let model = WindowTabsModel(window: anchorWindow)
        self.sharedRailModel = model
        let railView = VerticalTabRailAppKitView(model: model, ghostty: ghostty)
        leftRailAppKitView = railView
        return railView
    }

    private func ensureRightSidebarView() -> NSView {
        if let existing = rightSidebarView {
            return existing
        }
        let shell = RightSidebarAppKitShellView(state: rightSidebarState)
        shell.translatesAutoresizingMaskIntoConstraints = false
        rightSidebarView = shell
        return shell
    }

    private func ensureAdeckDaemonView(ghostty: Ghostty.App) -> NSView {
        if let existing = adeckDaemonView {
            return existing
        }
        let hosting = NSHostingView(rootView: SharedAdeckDaemonHostRootView(
            state: adeckDaemonState,
            ghostty: ghostty
        ))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        hosting.setContentHuggingPriority(.defaultLow, for: .horizontal)
        hosting.setContentHuggingPriority(.defaultLow, for: .vertical)
        hosting.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hosting.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        adeckDaemonView = hosting
        return hosting
    }

    private func resignFirstResponderIfInside(_ view: NSView) {
        guard let oldWindow = view.window,
              let responderView = oldWindow.firstResponder as? NSView,
              responderView === view || responderView.isDescendant(of: view) else {
            return
        }
        // Cleanly end active field-editor editing (e.g. History Session search)
        // in the outgoing window before detaching the shared chrome view.
        oldWindow.makeFirstResponder(nil)
    }

    private func mount(_ child: NSView, filling slot: NSView) {
        if child.superview != nil {
            if child.window != nil && child.window !== slot.window {
                resignFirstResponderIfInside(child)
            }
            child.removeFromSuperview()
        }
        slot.addSubview(child)
        child.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: slot.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: slot.trailingAnchor),
            child.topAnchor.constraint(equalTo: slot.topAnchor),
            child.bottomAnchor.constraint(equalTo: slot.bottomAnchor),
        ])
    }

    private func pruneReleasedMembers() {
        members = members.filter { $0.value.window != nil }
    }
}

/// Registry mapping each `NSWindowTabGroup` (or solo window) to its single
/// `TabGroupChromeCoordinator`.
@MainActor
final class TabGroupChromeCoordinatorRegistry {
    static let shared = TabGroupChromeCoordinatorRegistry()

    private var coordinatorsByGroup: [ObjectIdentifier: TabGroupChromeCoordinator] = [:]
    private var coordinatorsByWindow: [ObjectIdentifier: TabGroupChromeCoordinator] = [:]

    private init() {}

    func coordinator(
        for window: NSWindow,
        ghostty: Ghostty.App,
        materializeTabGroup: Bool = true
    ) -> TabGroupChromeCoordinator {
        let windowID = ObjectIdentifier(window)
        let currentGroup = materializeTabGroup ? window.tabGroup : nil

        if let group = currentGroup {
            let groupID = ObjectIdentifier(group)
            if let existingGroupCoordinator = coordinatorsByGroup[groupID] {
                if let previous = coordinatorsByWindow[windowID], previous !== existingGroupCoordinator {
                    previous.detach(window: window)
                    pruneIfEmpty(previous)
                }
                existingGroupCoordinator.attach(window: window, tabGroup: group)
                coordinatorsByWindow[windowID] = existingGroupCoordinator
                return existingGroupCoordinator
            }

            if let solo = coordinatorsByWindow[windowID],
               solo.tabGroup == nil || solo.tabGroup === group {
                solo.attach(window: window, tabGroup: group)
                coordinatorsByGroup[groupID] = solo
                absorbSiblings(in: group, except: window, into: solo)
                return solo
            }

            let created = TabGroupChromeCoordinator(window: window, tabGroup: group, ghostty: ghostty)
            coordinatorsByGroup[groupID] = created
            coordinatorsByWindow[windowID] = created
            absorbSiblings(in: group, except: window, into: created)
            return created
        }

        if let existing = coordinatorsByWindow[windowID] {
            return existing
        }

        let created = TabGroupChromeCoordinator(window: window, tabGroup: nil, ghostty: ghostty)
        coordinatorsByWindow[windowID] = created
        return created
    }

    private func absorbSiblings(
        in group: NSWindowTabGroup,
        except anchor: NSWindow,
        into coordinator: TabGroupChromeCoordinator
    ) {
        for sibling in group.windows where sibling !== anchor {
            let siblingID = ObjectIdentifier(sibling)
            if let previous = coordinatorsByWindow[siblingID], previous !== coordinator {
                previous.detach(window: sibling)
                pruneIfEmpty(previous)
            }
            coordinator.attach(window: sibling, tabGroup: group)
            coordinatorsByWindow[siblingID] = coordinator
        }
    }

    func activate(controller: TerminalController, in window: NSWindow) {
        guard let hostView = controller.workspaceHostView else { return }
        let coord = coordinator(for: window, ghostty: controller.ghostty, materializeTabGroup: true)
        coord.activate(controller: controller, window: window, hostView: hostView)
    }

    func existingCoordinator(for window: NSWindow) -> TabGroupChromeCoordinator? {
        coordinatorsByWindow[ObjectIdentifier(window)]
    }

    func unregister(window: NSWindow) {
        let windowID = ObjectIdentifier(window)
        guard let coordinator = coordinatorsByWindow.removeValue(forKey: windowID) else { return }
        coordinator.detach(window: window)
        if !coordinator.isEmpty, let group = coordinator.tabGroup {
            for sibling in group.windows where sibling !== window && sibling.contentView != nil && coordinatorsByWindow[ObjectIdentifier(sibling)] == nil {
                coordinatorsByWindow[ObjectIdentifier(sibling)] = coordinator
            }
        }
        pruneIfEmpty(coordinator)
    }

    private func pruneIfEmpty(_ coordinator: TabGroupChromeCoordinator) {
        guard coordinator.isEmpty else { return }
        coordinatorsByGroup = coordinatorsByGroup.filter { $0.value !== coordinator }
        coordinatorsByWindow = coordinatorsByWindow.filter { $0.value !== coordinator }
        coordinator.teardown()
    }
}
#endif
