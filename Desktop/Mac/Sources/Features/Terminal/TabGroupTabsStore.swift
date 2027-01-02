#if os(macOS)
import AppKit
import Combine
import Foundation
import AdeckHUD

/// Single source of truth for tab metadata across an entire native `NSWindowTabGroup`.
///
/// Replaces the legacy one-`WindowTabsModel`-per-tab design that tore down and rebuilt
/// O(tabs * surfaces) KVO/Combine observers on every tab switch. One store lives per
/// tab group (or solo window), keeps observers alive as long as the group has a visible
/// window, and handles tab selection changes in O(1) without full rebuilds.
@MainActor
final class TabGroupTabsStore: ObservableObject {
    @Published private(set) var tabs: [WindowTabsModel.Tab] = []
    @Published private(set) var selectedWindowID: ObjectIdentifier?

    /// Monotonic counter incremented whenever `tabs` or selection updates.
    private(set) var revision: UInt64 = 0

    /// Weak reference to the native tab group if this store tracks a multi-tab group.
    private(set) weak var tabGroup: NSWindowTabGroup?

    /// Member windows currently attached to this store (weakly referenced so closing
    /// windows never leak).
    private var members: [ObjectIdentifier: WeakWindowBox] = [:]

    /// KVO observations for each window's title, rebuilt only on topology change.
    private var titleObservations: [NSKeyValueObservation] = []

    /// Combine subscriptions for each controller/surface, rebuilt only on topology change.
    private var controllerCancellables: Set<AnyCancellable> = []
    private var observedTopologyKey: [String] = []

    private var sshRefreshTimer: Timer?
    private var pendingRebuildWorkItem: DispatchWorkItem?
    private var rebuildScheduled = false
    private var isGroupVisible = true
    private var needsRebuildWhenVisible = false

    private final class WeakWindowBox {
        weak var window: NSWindow?
        init(_ window: NSWindow) { self.window = window }
    }

    init(window: NSWindow, tabGroup: NSWindowTabGroup?) {
        self.tabGroup = tabGroup
        self.members[ObjectIdentifier(window)] = WeakWindowBox(window)
        self.isGroupVisible = Self.computeWindowVisible(window)

        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(handleTabsDidChange(_:)),
            name: .ghosttyTabsDidChange,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleAgentAttentionChange),
            name: .ghosttyAgentAttentionDidChange,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleAgentSessionChange(_:)),
            name: .agentSessionStateDidChange,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleAgentSessionChange(_:)),
            name: .ghosttyCommandDidFinish,
            object: nil
        )

        if isGroupVisible {
            rebuild(assumingSelected: window)
        } else {
            needsRebuildWhenVisible = true
        }
        syncSSHRefreshTimer()
    }

    deinit {
        pendingRebuildWorkItem?.cancel()
        sshRefreshTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    var isEmpty: Bool {
        pruneReleasedMembers()
        return members.isEmpty
    }

    func attach(window: NSWindow, tabGroup: NSWindowTabGroup?) {
        if let tabGroup, self.tabGroup == nil {
            self.tabGroup = tabGroup
        }
        members[ObjectIdentifier(window)] = WeakWindowBox(window)
        refreshGroupVisibility(triggerRebuildIfNeeded: true)
    }

    func detach(window: NSWindow) {
        let id = ObjectIdentifier(window)
        members.removeValue(forKey: id)
        if selectedWindowID == id {
            selectedWindowID = nil
        }
        pruneReleasedMembers()
        if members.isEmpty, let group = tabGroup {
            for sibling in group.windows where sibling !== window && Self.isLiveTabWindow(sibling) {
                members[ObjectIdentifier(sibling)] = WeakWindowBox(sibling)
            }
        }
        if members.isEmpty {
            teardown()
        } else {
            scheduleRebuild()
        }
    }

    func teardown() {
        pendingRebuildWorkItem?.cancel()
        pendingRebuildWorkItem = nil
        rebuildScheduled = false
        sshRefreshTimer?.invalidate()
        sshRefreshTimer = nil
        NotificationCenter.default.removeObserver(self)
        titleObservations = []
        controllerCancellables = []
        observedTopologyKey = []
        members.removeAll()
        tabs = []
        selectedWindowID = nil
        tabGroup = nil
        isGroupVisible = false
    }

    func noteWindowVisibilityChanged() {
        refreshGroupVisibility(triggerRebuildIfNeeded: true)
    }

    private func pruneReleasedMembers() {
        members = members.filter { $0.value.window != nil }
    }

    private var anyMemberWindow: NSWindow? {
        if let selected = tabGroup?.selectedWindow, Self.isLiveTabWindow(selected) {
            return selected
        }
        if let firstGroupWindow = tabGroup?.windows.first(where: Self.isLiveTabWindow) {
            return firstGroupWindow
        }
        for box in members.values {
            if let w = box.window { return w }
        }
        return nil
    }

    var orderedWindows: [NSWindow] {
        let candidates: [NSWindow]
        if let group = resolvedTabGroup(), !group.windows.isEmpty {
            candidates = group.windows
        } else if let anchor = anyMemberWindow {
            candidates = [anchor]
        } else {
            candidates = []
        }
        return candidates.filter(Self.isLiveTabWindow)
    }

    private func resolvedTabGroup() -> NSWindowTabGroup? {
        if let tabGroup { return tabGroup }
        for box in members.values {
            if let group = box.window?.tabGroup {
                self.tabGroup = group
                return group
            }
        }
        return nil
    }

    private static func computeWindowVisible(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window.occlusionState.contains(.visible) && !window.isMiniaturized
    }

    private func computeGroupVisible() -> Bool {
        let windows = orderedWindows
        if windows.isEmpty {
            return members.values.contains { Self.computeWindowVisible($0.window) }
        }
        return windows.contains { Self.computeWindowVisible($0) }
    }

    private func refreshGroupVisibility(triggerRebuildIfNeeded: Bool) {
        let visible = computeGroupVisible()
        if visible != isGroupVisible {
            isGroupVisible = visible
            if visible {
                if triggerRebuildIfNeeded && needsRebuildWhenVisible {
                    needsRebuildWhenVisible = false
                    pendingRebuildWorkItem?.cancel()
                    pendingRebuildWorkItem = nil
                    rebuildScheduled = false
                    rebuild()
                }
            } else {
                pendingRebuildWorkItem?.cancel()
                pendingRebuildWorkItem = nil
                rebuildScheduled = false
                // Note: keep KVO/Combine observers intact while the app is running so
                // unhiding or switching displays never pays a synchronous re-subscribe spike.
            }
            syncSSHRefreshTimer()
        }
    }

    private func syncSSHRefreshTimer() {
        guard isGroupVisible, !members.isEmpty else {
            sshRefreshTimer?.invalidate()
            sshRefreshTimer = nil
            return
        }
        guard sshRefreshTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSSHConnections()
            }
        }
        timer.tolerance = 0.5
        sshRefreshTimer = timer
    }

    /// Whether a debounced or visibility-deferred rebuild is waiting to refresh
    /// tab metadata (such as a recent `pwd` change that moves a tab across groups).
    var hasPendingRebuild: Bool {
        rebuildScheduled || needsRebuildWhenVisible
    }

    /// Synchronously ensures `tabs` reflects the latest tab-group topology and
    /// any pending metadata/directory rebuilds before computing visual order.
    func ensureFreshTabsForNavigation() {
        let windows = orderedWindows
        let matchesCurrentOrder = windows.count == tabs.count
            && zip(windows, tabs).allSatisfy { ObjectIdentifier($0) == $1.id }
        guard !matchesCurrentOrder || tabs.isEmpty || hasPendingRebuild else { return }
        needsRebuildWhenVisible = false
        pendingRebuildWorkItem?.cancel()
        pendingRebuildWorkItem = nil
        rebuildScheduled = false
        rebuild()
    }

    /// True when any live surface in `controller` has an unseen normal Agent
    /// completion (either from a hook-tracked session or an OSC `turnComplete`
    /// notification).
    static func hasUnseenCompletion(for controller: BaseTerminalController?) -> Bool {
        guard let controller else { return false }
        return controller.surfaceTree.contains { surface in
            !surface.processExited && (
                surface.unseenAgentCompletion
                    || AdeckHUDManager.shared.hasUnseenCompletion(forSurfaceId: surface.id.uuidString)
            )
        }
    }

    /// Fast-path selection update for tab switching.
    ///
    /// When the set and order of live windows in this group already match `tabs`,
    /// updates only the `isSelected` flag (plus live alert flags on the target
    /// tab so cleared bell/completion/attention dots vanish on frame 0 without
    /// waiting for the 60ms debounced rebuild) in O(1) without tearing down
    /// observers or scanning agent/SSH metadata across all tabs.
    /// Falls back to a full `rebuild(assumingSelected:)` only when the tab topology
    /// actually changed (e.g., new tab, closed tab, reordered tab, or initial build).
    func prepareSelection(targetWindow: NSWindow) {
        if !isGroupVisible && (Self.computeWindowVisible(targetWindow) || computeGroupVisible()) {
            isGroupVisible = true
            syncSSHRefreshTimer()
        }
        let targetID = ObjectIdentifier(targetWindow)
        let windows = orderedWindows
        let matchesCurrentOrder = windows.count == tabs.count
            && zip(windows, tabs).allSatisfy { ObjectIdentifier($0) == $1.id }

        if matchesCurrentOrder, !tabs.isEmpty {
            // Preserve any pending debounced or visibility-deferred rebuild
            // (e.g. a recent `cd`/title update) so directory-grouped visual
            // ordering does not go stale.
            let oldTarget = tabs.first(where: { $0.id == targetID })
            let targetController = (
                oldTarget?.hasBell == true
                    || oldTarget?.hasAgentAttention == true
                    || oldTarget?.hasUnseenAgentCompletion == true
            ) ? (targetWindow.windowController as? BaseTerminalController) : nil
            let liveTargetHasBell = (oldTarget?.hasBell == true)
                ? (targetController?.bell ?? false)
                : false
            let liveTargetHasAttention = (oldTarget?.hasAgentAttention == true)
                ? (targetController?.hasAgentAttention ?? false)
                : false
            let liveTargetHasUnseenCompletion = (oldTarget?.hasUnseenAgentCompletion == true)
                ? Self.hasUnseenCompletion(for: targetController)
                : false

            if selectedWindowID == targetID,
               let idx = tabs.firstIndex(where: { $0.id == targetID }),
               tabs[idx].isSelected,
               tabs[idx].hasBell == liveTargetHasBell,
               tabs[idx].hasAgentAttention == liveTargetHasAttention,
               tabs[idx].hasUnseenAgentCompletion == liveTargetHasUnseenCompletion {
                // Already synced to this exact selection and alert state (e.g.,
                // `select(_:)` already ran right before `windowDidBecomeKey` fired).
                return
            }

            var updated = tabs
            var changed = false
            for i in updated.indices {
                let shouldSelect = updated[i].id == targetID
                let old = updated[i]
                let nextHasBell = shouldSelect ? liveTargetHasBell : old.hasBell
                let nextHasAttention = shouldSelect ? liveTargetHasAttention : old.hasAgentAttention
                let nextHasUnseenCompletion = shouldSelect ? liveTargetHasUnseenCompletion : old.hasUnseenAgentCompletion
                if old.isSelected != shouldSelect
                    || old.hasBell != nextHasBell
                    || old.hasAgentAttention != nextHasAttention
                    || old.hasUnseenAgentCompletion != nextHasUnseenCompletion {
                    updated[i] = WindowTabsModel.Tab(
                        id: old.id,
                        title: old.title,
                        surfaceTitles: old.surfaceTitles,
                        isSelected: shouldSelect,
                        hasBell: nextHasBell,
                        hasAgentAttention: nextHasAttention,
                        tabColor: old.tabColor,
                        window: old.window,
                        pwd: old.pwd,
                        hasDeferredSurfaces: old.hasDeferredSurfaces,
                        isHibernated: old.isHibernated,
                        sshConnectionState: old.sshConnectionState,
                        remotePromptDirectory: old.remotePromptDirectory,
                        agentSessionTitle: old.agentSessionTitle,
                        agentExecutionStatus: old.agentExecutionStatus,
                        hasUnseenAgentCompletion: nextHasUnseenCompletion,
                        agentSource: old.agentSource,
                        isVisualAgent: old.isVisualAgent
                    )
                    changed = true
                }
            }
            selectedWindowID = targetID
            if changed {
                revision &+= 1
                tabs = updated
                TabSwitchProfiler.shared.recordSelectionOnlyUpdate()
            }
            return
        }

        // Topology changed or store has not built yet: perform a full rebuild once.
        needsRebuildWhenVisible = false
        pendingRebuildWorkItem?.cancel()
        pendingRebuildWorkItem = nil
        rebuildScheduled = false
        rebuild(assumingSelected: targetWindow)
    }

    func scheduleRebuild() {
        if !isGroupVisible && computeGroupVisible() {
            isGroupVisible = true
            syncSSHRefreshTimer()
        }
        guard isGroupVisible else {
            needsRebuildWhenVisible = true
            return
        }
        guard !rebuildScheduled else { return }
        rebuildScheduled = true
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.rebuildScheduled = false
            self.pendingRebuildWorkItem = nil
            guard self.isGroupVisible else {
                self.needsRebuildWhenVisible = true
                return
            }
            self.rebuild()
        }
        pendingRebuildWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60), execute: work)
    }

    func rebuild(assumingSelected selectedOverride: NSWindow? = nil) {
        let windows = orderedWindows
        guard !windows.isEmpty else {
            if !tabs.isEmpty {
                revision &+= 1
                tabs = []
            }
            selectedWindowID = nil
            return
        }

        TabSwitchProfiler.shared.recordFullRebuild()

        let selected = selectedOverride
            ?? resolvedTabGroup()?.selectedWindow
            ?? windows.first

        // Re-subscribe to per-window title (KVO) and per-controller published state
        // (Combine) only when window/surface topology actually changes.
        let topologyKey: [String] = windows.flatMap { w -> [String] in
            var keys = ["w:\(ObjectIdentifier(w))"]
            if let controller = w.windowController as? BaseTerminalController {
                for surface in controller.surfaceTree {
                    keys.append("s:\(surface.id.uuidString)")
                }
            }
            return keys
        }
        if topologyKey != observedTopologyKey {
            observedTopologyKey = topologyKey
            titleObservations = windows.map { w in
                w.observe(\.title, options: [.new]) { [weak self] _, _ in
                    Task { @MainActor in self?.scheduleRebuild() }
                }
            }
            controllerCancellables = []
            for w in windows {
                guard let controller = w.windowController as? BaseTerminalController else { continue }
                controller.objectWillChange
                    .sink { [weak self] _ in Task { @MainActor in self?.scheduleRebuild() } }
                    .store(in: &controllerCancellables)

                for surface in controller.surfaceTree {
                    surface.$pwd
                        .dropFirst()
                        .sink { [weak self] _ in Task { @MainActor in self?.scheduleRebuild() } }
                        .store(in: &controllerCancellables)
                    surface.$title
                        .dropFirst()
                        .sink { [weak self] _ in Task { @MainActor in self?.scheduleRebuild() } }
                        .store(in: &controllerCancellables)
                    surface.$unseenAgentCompletion
                        .dropFirst()
                        .sink { [weak self] _ in Task { @MainActor in self?.scheduleRebuild() } }
                        .store(in: &controllerCancellables)
                }
            }
        }

        let localHostnames = VerticalTabRail.localHostnames
        let updatedTabs = windows.map { w in
            let controller = w.windowController as? BaseTerminalController
            let visualPresentation = controller?.visualAgentPresentation
            let visualCreationTitle: String? = {
                switch visualPresentation {
                case .creating:
                    return String(localized: "New Agent Session")
                case .streamingSession(let binding):
                    return binding.title ?? binding.displayName
                default:
                    return nil
                }
            }()
            let visualPendingAgentTitle: String? = {
                guard case .session(let binding) = visualPresentation,
                      binding.record.isSyntheticSessionID else { return nil }
                return binding.record.source.displayName
            }()
            let visualStreamingStatus: AgentTabExecutionStatus? = {
                guard case .streamingSession(let binding) = visualPresentation else { return nil }
                return binding.isRunning ? .working : nil
            }()
            let rawTitle = w.title
            let resolvedTitle = visualCreationTitle
                ?? (rawTitle.isEmpty ? String(localized: "Terminal") : rawTitle)
            let focusedID = controller?.focusedSurface?.id
            let hasManualOverride = controller?.titleOverride?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty == false
            let visualAgentSource = TabRailAgentResolver.visualAgentSource(for: visualPresentation)
            let isFullTabVisual = visualPresentation != nil
            let paneVisualSessions = controller?.paneVisualAgentSessions ?? [:]
            let liveSurfaceTitles: [WindowTabsModel.Tab.SurfaceTitle] = controller?.surfaceTree.map { surface in
                let presentation = WindowTabsModel.agentPresentation(for: surface)
                let paneVisualBinding = paneVisualSessions[surface.id]
                let paneVisualSource = paneVisualBinding.flatMap {
                    TabRailAgentResolver.normalizedCanonicalSource($0.record.source.id)
                }
                let fallbackSurfaceTitle = visualCreationTitle
                    ?? (surface.title.isEmpty ? String(localized: "Terminal") : surface.title)
                let effectiveAgentTitle = visualCreationTitle == nil
                    ? (presentation.title ?? visualPendingAgentTitle)
                    : nil
                let resolvedSurfaceSource = visualAgentSource ?? paneVisualSource ?? presentation.source
                return WindowTabsModel.Tab.SurfaceTitle(
                    id: surface.id,
                    title: fallbackSurfaceTitle,
                    isFocused: surface.id == focusedID,
                    agentSessionTitle: effectiveAgentTitle,
                    agentExecutionStatus: presentation.executionStatus,
                    agentSource: resolvedSurfaceSource,
                    isVisualAgent: isFullTabVisual || paneVisualBinding != nil
                )
            } ?? []
            let deferredSurfaces = (controller as? TerminalController)?.deferredSurfaceMetadata ?? []
            let surfaceTitles = liveSurfaceTitles.isEmpty ? deferredSurfaces.map { surface in
                WindowTabsModel.Tab.SurfaceTitle(
                    id: surface.id,
                    title: visualCreationTitle ?? surface.title ?? String(localized: "Terminal"),
                    isFocused: surface.isFocused,
                    agentSource: visualAgentSource
                        ?? TabRailAgentResolver.normalizedCanonicalSource(surface.resumeAgentID),
                    isVisualAgent: isFullTabVisual
                )
            } : liveSurfaceTitles
            let activeSurface = controller?.focusedSurface ?? controller?.surfaceTree.first
            let sshState = activeSurface?.sshConnectionState ?? .unknown
            let isSelected = w === selected
            let focusedSurfaceEntry = surfaceTitles.first(where: \.isFocused) ?? surfaceTitles.first
            let focusedSurfaceTitle = focusedSurfaceEntry?.title
            let resolvedAgentTitle = hasManualOverride ? nil : focusedSurfaceEntry?.agentSessionTitle
            let resolvedAgentSource = visualAgentSource
                ?? focusedSurfaceEntry?.agentSource
                ?? surfaceTitles.compactMap(\.agentSource).first
            let resolvedIsVisualAgent = isFullTabVisual || (focusedSurfaceEntry?.isVisualAgent == true)
            let resolvedExecutionStatus: AgentTabExecutionStatus? = {
                if case .streamingSession = visualPresentation {
                    return visualStreamingStatus
                }
                return WindowTabsModel.combinedExecutionStatus(
                    surfaceTitles.map { st in
                        TabRailAgentResolver.effectiveExecutionStatus(
                            for: st.title,
                            hookExecutionStatus: st.agentExecutionStatus
                        )
                    }
                )
            }()
            let titleCandidates = [focusedSurfaceTitle, resolvedTitle].compactMap { $0 }
            let remotePromptDirectory = WindowTabsModel.resolveRemotePromptDirectory(
                titleCandidates: titleCandidates,
                surface: activeSurface,
                sshState: sshState,
                isSelected: isSelected,
                localHostnames: localHostnames
            )
            let terminalController = controller as? TerminalController
            let resolvedPwd: String? = {
                if case .creating(let draft) = visualPresentation {
                    return draft.normalizedWorkingDirectory
                }
                if case .streamingSession(let binding) = visualPresentation {
                    return binding.workingDirectory
                }
                return WorkspaceTargetResolver.canonicalLocalDirectoryPath(
                    for: controller?.focusedSurface ?? controller?.surfaceTree.first,
                    deferredWorkingDirectory: terminalController?.deferredWorkingDirectory
                )
            }()
            let resolvedHasUnseenCompletion = Self.hasUnseenCompletion(for: controller)
            return WindowTabsModel.Tab(
                id: ObjectIdentifier(w),
                title: resolvedTitle,
                surfaceTitles: surfaceTitles,
                isSelected: isSelected,
                hasBell: controller?.bell ?? false,
                hasAgentAttention: controller?.hasAgentAttention ?? false,
                tabColor: (w as? TerminalWindow)?.tabColor ?? .none,
                window: w,
                pwd: resolvedPwd,
                hasDeferredSurfaces: terminalController?.hasDeferredSurfaces ?? false,
                isHibernated: terminalController?.isHibernated ?? false,
                sshConnectionState: sshState,
                remotePromptDirectory: remotePromptDirectory,
                agentSessionTitle: resolvedAgentTitle,
                agentExecutionStatus: resolvedExecutionStatus,
                hasUnseenAgentCompletion: resolvedHasUnseenCompletion,
                agentSource: resolvedAgentSource,
                isVisualAgent: resolvedIsVisualAgent
            )
        }

        selectedWindowID = selected.map(ObjectIdentifier.init)
        if tabs != updatedTabs {
            revision &+= 1
            tabs = updatedTabs
        }
    }

    private static func isLiveTabWindow(_ window: NSWindow) -> Bool {
        guard let controller = window.windowController as? BaseTerminalController else {
            return false
        }
        let hasLiveSession = (controller as? TerminalController)?.hasPersistableSession
            ?? (controller.surfaceTree.root != nil)
        let hasVisualAgent = controller.visualAgentPresentation != nil && !controller.isClosingWindow
        return WindowTabsModel.shouldIncludeTab(
            hasContentView: window.contentView != nil,
            hasPersistableSession: hasLiveSession || hasVisualAgent
        )
    }

    @objc nonisolated private func handleTabsDidChange(_ notification: Notification) {
        let postedGroup = notification.object as? NSWindowTabGroup
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let postedGroup, let ownGroup = self.resolvedTabGroup(), postedGroup !== ownGroup {
                return
            }
            // If topology and selection already match what we just synced, avoid scheduling
            // an extra rebuild wave right after a tab switch.
            let windows = self.orderedWindows
            let selected = self.resolvedTabGroup()?.selectedWindow ?? windows.first
            let topologyMatches = windows.count == self.tabs.count
                && zip(windows, self.tabs).allSatisfy { ObjectIdentifier($0) == $1.id }
            let selectionMatches = selected.map(ObjectIdentifier.init) == self.selectedWindowID
            if topologyMatches && selectionMatches && !self.needsRebuildWhenVisible {
                return
            }
            self.scheduleRebuild()
        }
    }

    @objc nonisolated private func handleAgentAttentionChange() {
        Task { @MainActor [weak self] in
            self?.scheduleRebuild()
        }
    }

    @objc nonisolated private func handleAgentSessionChange(_ notification: Notification) {
        let affectedSurfaceIDs = notification.userInfo?[Notification.Name.agentSessionSurfaceIDsKey] as? [String]
        let affectedSet = affectedSurfaceIDs.map(Set.init)
        Task { @MainActor [weak self] in
            guard let self else { return }
            if !self.isGroupVisible && self.computeGroupVisible() {
                self.isGroupVisible = true
                self.syncSSHRefreshTimer()
            }
            guard self.isGroupVisible else {
                self.needsRebuildWhenVisible = true
                return
            }
            self.refreshAgentSessionStateIfChanged(affectedSurfaceIDs: affectedSet)
        }
    }

    private func refreshAgentSessionStateIfChanged(affectedSurfaceIDs: Set<String>?) {
        for tab in tabs {
            guard let controller = tab.window.windowController as? BaseTerminalController else { continue }
            let liveSurfaces = Array(controller.surfaceTree)
            guard !liveSurfaces.isEmpty else { continue }
            if let affectedSurfaceIDs {
                let matchesWindow = liveSurfaces.contains { affectedSurfaceIDs.contains($0.id.uuidString) }
                guard matchesWindow else { continue }
            }
            let hasManualOverride = controller.titleOverride?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty == false
            let isVisualCreation = controller.visualAgentPresentation?.isCreating == true
            let presentations = liveSurfaces.map { surface in
                (id: surface.id, presentation: WindowTabsModel.agentPresentation(for: surface))
            }
            let focusedID = controller.focusedSurface?.id ?? liveSurfaces.first?.id
            let focusedPresentation = presentations.first(where: { $0.id == focusedID })?.presentation
                ?? presentations.first?.presentation
            let visualAgentSource = TabRailAgentResolver.visualAgentSource(for: controller.visualAgentPresentation)
            let isFullTabVisual = controller.visualAgentPresentation != nil
            let paneVisualSessions = controller.paneVisualAgentSessions
            let focusedPaneVisual = focusedID.flatMap { paneVisualSessions[$0] }
            let resolvedTabAgentTitle = (hasManualOverride || isVisualCreation) ? nil : focusedPresentation?.title
            let resolvedTabAgentSource = visualAgentSource
                ?? focusedPaneVisual.flatMap { TabRailAgentResolver.normalizedCanonicalSource($0.record.source.id) }
                ?? focusedPresentation?.source
                ?? presentations.compactMap(\.presentation.source).first
            let resolvedIsVisualAgent = isFullTabVisual || focusedPaneVisual != nil
            let resolvedTabExecutionStatus = WindowTabsModel.combinedExecutionStatus(
                presentations.enumerated().map { idx, entry in
                    let rawTitle = idx < liveSurfaces.count ? liveSurfaces[idx].title : ""
                    return TabRailAgentResolver.effectiveExecutionStatus(
                        for: rawTitle,
                        hookExecutionStatus: entry.presentation.executionStatus
                    )
                }
            )
            let resolvedHasUnseenCompletion = Self.hasUnseenCompletion(for: controller)
            if resolvedTabAgentTitle != tab.agentSessionTitle
                || resolvedTabAgentSource != tab.agentSource
                || resolvedIsVisualAgent != tab.isVisualAgent
                || resolvedTabExecutionStatus != tab.agentExecutionStatus
                || resolvedHasUnseenCompletion != tab.hasUnseenAgentCompletion {
                scheduleRebuild()
                return
            }
            if liveSurfaces.count > 1 {
                let existingByID = Dictionary(
                    uniqueKeysWithValues: tab.surfaceTitles.map {
                        ($0.id, (title: $0.agentSessionTitle, status: $0.agentExecutionStatus, source: $0.agentSource))
                    }
                )
                for entry in presentations {
                    let existing = existingByID[entry.id]
                    if entry.presentation.title != existing?.title
                        || entry.presentation.executionStatus != existing?.status
                        || (visualAgentSource ?? entry.presentation.source) != existing?.source {
                        scheduleRebuild()
                        return
                    }
                }
            }
        }
    }

    private func refreshSSHConnections() {
        guard isGroupVisible,
              let keyWindow = NSApp.keyWindow,
              orderedWindows.contains(where: { $0 === keyWindow }) else { return }
        let localHostnames = VerticalTabRail.localHostnames
        for tab in tabs {
            let controller = tab.window.windowController as? BaseTerminalController
            let surface = controller?.focusedSurface ?? controller?.surfaceTree.first
            let state = surface?.sshConnectionState ?? .unknown
            if state != tab.sshConnectionState {
                scheduleRebuild()
                return
            }
            let titleCandidates = VerticalTabRail.hostTitleCandidates(for: tab)
            let remoteDir = WindowTabsModel.resolveRemotePromptDirectory(
                titleCandidates: titleCandidates,
                surface: surface,
                sshState: state,
                isSelected: tab.isSelected,
                localHostnames: localHostnames
            )
            if remoteDir != tab.remotePromptDirectory {
                scheduleRebuild()
                return
            }
            // Hook-free foreground process transition detection (O(1) per-PID cache hit
            // while steady; triggers an incremental row update when a user launches or
            // exits a Coding Agent CLI inside a local terminal with Hooks disabled).
            if let controller, !controller.surfaceTree.isEmpty {
                let visualSource = TabRailAgentResolver.visualAgentSource(for: controller.visualAgentPresentation)
                if visualSource == nil {
                    let existingByID = Dictionary(uniqueKeysWithValues: tab.surfaceTitles.map { ($0.id, $0.agentSource) })
                    for liveSurface in controller.surfaceTree where !liveSurface.processExited {
                        let hookSource = AdeckHUDManager.shared.currentAgentTitleContext(
                            forSurfaceId: liveSurface.id.uuidString,
                            foregroundProcess: {
                                (
                                    pid: liveSurface.surfaceModel?.foregroundPID,
                                    executablePath: liveSurface.surfaceModel?.foregroundExecutablePath
                                )
                            }
                        )?.source
                        let currentSource = TabRailAgentResolver.resolveAgentSource(
                            for: liveSurface,
                            hookSource: hookSource
                        )
                        if currentSource != existingByID[liveSurface.id] {
                            scheduleRebuild()
                            return
                        }
                    }
                }
            }
        }
    }
}

/// Manages one `TabGroupTabsStore` per native `NSWindowTabGroup` (or solo window).
///
/// Automatically merges solo stores when a window joins an existing tab group, and
/// cleans up empty stores when windows close.
@MainActor
final class TabGroupTabsStoreRegistry {
    static let shared = TabGroupTabsStoreRegistry()

    private var storesByGroup: [ObjectIdentifier: TabGroupTabsStore] = [:]
    private var storesByWindow: [ObjectIdentifier: TabGroupTabsStore] = [:]

    private init() {}

    /// Returns the shared store for `window`'s current `NSWindowTabGroup` (or creates
    /// a dedicated store if `window` is not yet grouped). Safe to call repeatedly as
    /// windows join or split tab groups.
    ///
    /// Pass `materializeTabGroup: false` during early window setup when the window is
    /// not yet visible so we avoid eagerly materializing AppKit's tab-group machinery.
    func store(for window: NSWindow, materializeTabGroup: Bool = true) -> TabGroupTabsStore {
        let windowID = ObjectIdentifier(window)
        let currentGroup = materializeTabGroup ? window.tabGroup : nil

        if let group = currentGroup {
            let groupID = ObjectIdentifier(group)
            if let existingGroupStore = storesByGroup[groupID] {
                if let previousStore = storesByWindow[windowID], previousStore !== existingGroupStore {
                    previousStore.detach(window: window)
                    pruneIfEmpty(previousStore)
                }
                existingGroupStore.attach(window: window, tabGroup: group)
                storesByWindow[windowID] = existingGroupStore
                return existingGroupStore
            }

            // Promote an existing solo store for this window into the group store
            // and absorb any sibling windows already attached to the same native group.
            if let soloStore = storesByWindow[windowID], soloStore.tabGroup == nil || soloStore.tabGroup === group {
                soloStore.attach(window: window, tabGroup: group)
                storesByGroup[groupID] = soloStore
                absorbSiblings(in: group, except: window, into: soloStore)
                return soloStore
            }

            let created = TabGroupTabsStore(window: window, tabGroup: group)
            storesByGroup[groupID] = created
            storesByWindow[windowID] = created
            absorbSiblings(in: group, except: window, into: created)
            return created
        }

        if let existing = storesByWindow[windowID] {
            return existing
        }

        let created = TabGroupTabsStore(window: window, tabGroup: nil)
        storesByWindow[windowID] = created
        return created
    }

    private func absorbSiblings(
        in group: NSWindowTabGroup,
        except anchor: NSWindow,
        into store: TabGroupTabsStore
    ) {
        for sibling in group.windows where sibling !== anchor {
            let siblingID = ObjectIdentifier(sibling)
            if let previous = storesByWindow[siblingID], previous !== store {
                previous.detach(window: sibling)
                pruneIfEmpty(previous)
            }
            store.attach(window: sibling, tabGroup: group)
            storesByWindow[siblingID] = store
        }
    }

    func unregister(window: NSWindow) {
        let windowID = ObjectIdentifier(window)
        guard let store = storesByWindow.removeValue(forKey: windowID) else { return }
        store.detach(window: window)
        if !store.isEmpty, let group = store.tabGroup {
            for sibling in group.windows where sibling !== window && storesByWindow[ObjectIdentifier(sibling)] == nil {
                storesByWindow[ObjectIdentifier(sibling)] = store
            }
        }
        pruneIfEmpty(store)
    }

    private func pruneIfEmpty(_ store: TabGroupTabsStore) {
        guard store.isEmpty else { return }
        storesByGroup = storesByGroup.filter { $0.value !== store }
        storesByWindow = storesByWindow.filter { $0.value !== store }
        store.teardown()
    }
}
#endif
