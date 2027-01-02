import Cocoa
import SwiftUI
import Combine
import AdeckCore
import AdeckHUD
import GhosttyKit

@MainActor
protocol TerminalTabNavigationHandling: AnyObject {
    func handleGotoTab(
        from surface: Ghostty.SurfaceView,
        tab: ghostty_action_goto_tab_e
    ) -> Bool
}

enum TerminalTabNavigation {
    static func destinationIndex(
        requested: Int32,
        selectedIndex: Int,
        count: Int
    ) -> Int? {
        guard count > 0, selectedIndex >= 0, selectedIndex < count else { return nil }
        if requested == GHOSTTY_GOTO_TAB_PREVIOUS.rawValue {
            return (selectedIndex - 1 + count) % count
        }
        if requested == GHOSTTY_GOTO_TAB_NEXT.rawValue {
            return (selectedIndex + 1) % count
        }
        if requested == GHOSTTY_GOTO_TAB_LAST.rawValue {
            return count - 1
        }
        guard requested > 0 else { return nil }
        return min(Int(requested - 1), count - 1)
    }

    /// Returns whether previous/next tab cycling from `selected` can reach a
    /// different visible (non-collapsed) tab.
    static func canCycleTabs<Element>(
        selected: Element,
        navigableOrder: [Element],
        isSame: (Element, Element) -> Bool
    ) -> Bool {
        guard !navigableOrder.isEmpty else { return false }
        if navigableOrder.count > 1 { return true }
        return !navigableOrder.contains(where: { isSame($0, selected) })
    }

    /// Resolves the destination tab for previous/next/last/numeric (`⌘1…⌘9`)
    /// navigation while skipping tabs hidden inside collapsed directory groups.
    ///
    /// - Parameters:
    ///   - requested: Raw `ghostty_action_goto_tab_e` value.
    ///   - selected: Currently active tab (which may itself be inside a
    ///     collapsed group and thus absent from `navigableOrder`).
    ///   - visualOrder: All tabs in canonical top-to-bottom visual order.
    ///   - navigableOrder: Visible (non-collapsed) tabs in the same relative
    ///     order as `visualOrder`.
    ///   - isSame: Identity predicate matching two elements.
    static func destination<Element>(
        requested: Int32,
        selected: Element,
        visualOrder: [Element],
        navigableOrder: [Element],
        isSame: (Element, Element) -> Bool
    ) -> Element? {
        guard !navigableOrder.isEmpty else { return nil }

        if requested == GHOSTTY_GOTO_TAB_PREVIOUS.rawValue
            || requested == GHOSTTY_GOTO_TAB_NEXT.rawValue {
            let step = (requested == GHOSTTY_GOTO_TAB_PREVIOUS.rawValue) ? -1 : 1
            if let navIndex = navigableOrder.firstIndex(where: { isSame($0, selected) }) {
                guard navigableOrder.count > 1 else { return nil }
                let targetIndex = (navIndex + step + navigableOrder.count) % navigableOrder.count
                return navigableOrder[targetIndex]
            }
            // The active tab lives inside a collapsed group: step outward from
            // its position in the full visual order until we hit the nearest
            // visible tab in the requested direction (wrapping around).
            if let fullIndex = visualOrder.firstIndex(where: { isSame($0, selected) }),
               visualOrder.count > 1 {
                for offset in 1..<visualOrder.count {
                    let candidateIndex =
                        (fullIndex + step * offset + visualOrder.count) % visualOrder.count
                    let candidate = visualOrder[candidateIndex]
                    if navigableOrder.contains(where: { isSame($0, candidate) }) {
                        return candidate
                    }
                }
            }
            return step < 0 ? navigableOrder.last : navigableOrder.first
        }

        if requested == GHOSTTY_GOTO_TAB_LAST.rawValue {
            return navigableOrder.last
        }

        guard requested > 0 else { return nil }
        let targetIndex = min(Int(requested - 1), navigableOrder.count - 1)
        return navigableOrder[targetIndex]
    }
}

enum TerminalShortcutFocusPolicy {
    static func canHandle(
        isKeyWindow: Bool,
        targetBelongsToWindow: Bool,
        targetIsFirstResponder: Bool
    ) -> Bool {
        isKeyWindow && targetBelongsToWindow && targetIsFirstResponder
    }
}

enum TerminalFocusRestorationPolicy {
    /// Returns true when activating/keying a terminal window should move
    /// `firstResponder` onto its active `Ghostty.SurfaceView` rather than
    /// leaving focus on the window itself or non-input chrome views.
    static func shouldRestoreTerminalFirstResponder(
        isCoveredByOverlay: Bool,
        isFocusedToolDeckShowingToolTab: Bool,
        commandPaletteIsShowing: Bool,
        hasAgentSessionDrawer: Bool,
        hasAttachedSheet: Bool,
        hasActiveTerminalSearch: Bool,
        responderIsLiveSurfaceInTree: Bool,
        responderIsProtectedInteractiveInput: Bool,
        preserveProtectedResponder: Bool = true
    ) -> Bool {
        guard !isCoveredByOverlay,
              !commandPaletteIsShowing,
              !hasAttachedSheet,
              !hasActiveTerminalSearch,
              !responderIsLiveSurfaceInTree else {
            return false
        }
        if preserveProtectedResponder {
            guard !isFocusedToolDeckShowingToolTab,
                  !hasAgentSessionDrawer,
                  !responderIsProtectedInteractiveInput else {
                return false
            }
        }
        return true
    }
}

/// App-wide expansion state for the right sidebar in normal terminal windows.
/// Quick Terminal deliberately does not subscribe to this state.
@MainActor
final class RightSidebarVisibility: ObservableObject {
    static let shared = RightSidebarVisibility()

    @Published private(set) var isExpanded = true

    private init() {}

    func toggle() {
        isExpanded.toggle()
    }

    func expand() {
        isExpanded = true
    }
}

/// A base class for windows that can contain Ghostty windows. This base class implements
/// the bare minimum functionality that every terminal window in Ghostty should implement.
///
/// Usage: Specify this as the base class of your window controller for the window that contains
/// a terminal. The window controller must also be the window delegate OR the window delegate
/// functions on this base class must be called by your own custom delegate. For the terminal
/// view the TerminalView SwiftUI view must be used and this class is the view model and
/// delegate.
///
/// Special considerations to implement:
///
///   - Fullscreen: you must manually listen for the right notification and implement the
///   callback that calls toggleFullscreen on this base class.
///
/// Notably, things this class does NOT implement (not exhaustive):
///
///   - Tabbing, because there are many ways to get tabbed behavior in macOS and we
///   don't want to be opinionated about it.
///   - Window restoration or save state
///   - Window visual styles (such as titlebar colors)
///
/// The primary idea of all the behaviors we don't implement here are that subclasses may not
/// want these behaviors.
class BaseTerminalController: NSWindowController,
                              NSWindowDelegate,
                              TerminalViewDelegate,
                              TerminalViewModel,
                              ClipboardConfirmationViewDelegate,
                              FullscreenDelegate {
    static var allLive: [BaseTerminalController] {
        NSApplication.shared.windows.compactMap { window in
            guard window.contentView != nil,
                  let controller = window.windowController as? BaseTerminalController,
                  !controller.isClosingWindow,
                  !controller.allManagedSurfaces.isEmpty else { return nil }
            return controller
        }
    }

    /// All live terminal surfaces managed by this controller. Normal terminal
    /// windows own a single `surfaceTree`; multi-tab hosts such as
    /// `AdeckDaemonWindowController` override this to expose every embedded
    /// child-agent sub-tab surface (active and background) to AdeckHUD,
    /// ChannelCoordinator, and Remote Access.
    var allManagedSurfaces: [Ghostty.SurfaceView] {
        Array(surfaceTree)
    }

    func ownsManagedSurface(_ surface: Ghostty.SurfaceView) -> Bool {
        surfaceTree.contains(surface)
    }

    func registerManagedSurface(_ surface: Ghostty.SurfaceView) {
        Self.surfaceControllers.setObject(self, forKey: surface)
    }

    func unregisterManagedSurface(_ surface: Ghostty.SurfaceView) {
        if Self.surfaceControllers.object(forKey: surface) === self {
            Self.surfaceControllers.removeObject(forKey: surface)
        }
    }

    /// Hook for subclasses hosting surfaces outside `self.surfaceTree` (e.g.
    /// embedded AdeckDaemon child sub-tabs) to react when Ghostty reports that
    /// a surface closed or its process exited.
    func handleExternalSurfaceClose(_ target: Ghostty.SurfaceView, processAlive: Bool) {}

    /// Weak surface-to-controller ownership independent of AppKit's transient
    /// view and window attachment state.
    private static let surfaceControllers =
        NSMapTable<Ghostty.SurfaceView, BaseTerminalController>.weakToWeakObjects()

    /// Timestamp when this controller's window was last visible to the user,
    /// used to delay background GPU render-target reclamation.
    private(set) var lastVisibleAt: Date = Date()
    private var hasReleasedIdleRenderTargets = false

    /// The app instance that this terminal view will represent.
    let ghostty: Ghostty.App

    /// The currently focused surface.
    var focusedSurface: Ghostty.SurfaceView? {
        didSet {
            syncFocusToSurfaceTree()
            (window as? TerminalWindow)?.syncWindowTitleAppearance()
        }
    }

    /// The tree of splits within this terminal window.
    @Published var surfaceTree: SplitTree<Ghostty.SurfaceView> = .init() {
        didSet {
            Self.updateSurfaceControllers(self, from: oldValue, to: surfaceTree)
            surfaceTreeDidChange(from: oldValue, to: surfaceTree)
        }
    }

    /// Keep a placeholder visible until the selected lazy tab has live surfaces.
    @Published var terminalIsRestoring = false

    /// This can be set to show/hide the command palette.
    @Published var commandPaletteIsShowing: Bool = false

    /// True whenever either the Command Palette or an inline cursor-anchored Bot Mention popover is open.
    var isOverlayPaletteShowing: Bool {
        commandPaletteIsShowing || (focusedSurface?.isBotMentionPickerVisible == true)
    }

    /// Whether the right sidebar is visible in this terminal window.
    @Published var rightSidebarIsExpanded: Bool = false

    @Published var rightSidebarSelectedModule: SidebarModule = .agent {
        didSet {
            guard rightSidebarSelectedModule != oldValue else { return }
            invalidateRestorableState()
            SessionPersistence.scheduleSave { [ghostty] in ghostty.config.windowSaveState }
        }
    }

    /// Subscription used by normal terminal windows to share one sidebar state.
    private var rightSidebarVisibilityCancellable: AnyCancellable?

    /// Set when restoration attached a surface while its native tab was not selected.
    private var restoreFirstResponderOnNextKey = false

    /// Set during an explicit tab switch (rail click, keyboard shortcut, native
    /// tab bar switch, or MRU close fallback) so the incoming `windowDidBecomeKey`
    /// transfers focus straight to the visible center terminal rather than
    /// preserving a stale text/sidebar/Winc responder.
    private var pendingExplicitTabSwitchFocus = false

    /// Set if the terminal view should show the update overlay.
    @Published var updateOverlayIsVisible: Bool = false

    /// Right-edge slide-in drawer presenting an Agent session detail view.
    @Published var agentSessionDrawer: AgentSessionDrawerPresentation? = nil
    private var agentSessionDrawerTurnJumpToken: Int = 0

    /// Full-page visual Agent presentation covering the tab's center terminal canvas.
    @Published var visualAgentPresentation: TerminalVisualAgentPresentation? = nil {
        didSet {
            guard visualAgentPresentation != oldValue else { return }
            if visualAgentPresentation != nil,
               let window,
               window.firstResponder is Ghostty.SurfaceView {
                window.makeFirstResponder(window.contentView)
            }
            syncSurfaceTreeOcclusionState(forceRefreshIfVisible: visualAgentPresentation == nil)
            syncFocusToSurfaceTree()
            notifyVisualAgentPresentationDidChange()
        }
    }

    /// Experimental per-split-pane Visual Agent sessions keyed by each leaf
    /// `Ghostty.SurfaceView.id`. Only populated when
    /// `ExperimentalFeaturesSettings.splitPaneVisualAgentEnabled` is enabled in a
    /// split terminal tab so sibling panes remain visible and interactive.
    @Published var paneVisualAgentSessions: [UUID: VisualAgentSessionBinding] = [:] {
        didSet {
            guard paneVisualAgentSessions != oldValue else { return }
            if let window,
               let activeSurface = window.firstResponder as? Ghostty.SurfaceView,
               paneVisualAgentSessions[activeSurface.id] != nil
                || (focusedSurface != nil && focusedSurface !== activeSurface) {
                window.makeFirstResponder(window.contentView)
            }
            syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)
            syncFocusToSurfaceTree()
            notifyVisualAgentPresentationDidChange()
        }
    }

    /// Pure routing gate deciding whether opening a live Visual Agent session
    /// should swap only the target split pane instead of the full tab canvas.
    static func shouldPresentVisualSessionInSplitPane(
        experimentalEnabled: Bool,
        isSplitTree: Bool,
        hasExistingPaneSession: Bool
    ) -> Bool {
        guard experimentalEnabled else { return false }
        return isSplitTree || hasExistingPaneSession
    }

    /// Pure per-leaf visibility gate so a terminal surface covered by a split-pane
    /// Visual Agent view pauses Metal rendering and allows IOSurface reclamation
    /// without affecting sibling visible panes.
    static func shouldRenderLeafSurface(
        treeVisible: Bool,
        isPaneCoveredByVisualAgent: Bool
    ) -> Bool {
        treeVisible && !isPaneCoveredByVisualAgent
    }

    func isPaneShowingVisualAgent(_ surfaceID: UUID) -> Bool {
        paneVisualAgentSessions[surfaceID] != nil
    }

    func isShowingVisualSession(forSurfaceID surfaceID: UUID? = nil) -> Bool {
        if visualAgentPresentation?.isSession == true {
            return true
        }
        if let surfaceID {
            return paneVisualAgentSessions[surfaceID] != nil
        }
        if let targetID = (focusedSurface ?? surfaceTree.first)?.id {
            return paneVisualAgentSessions[targetID] != nil
        }
        return false
    }

    /// True when the native terminal canvas has ever been displayed in this tab
    /// (true by default for normal terminal tabs; false for newly created visual
    /// Agent tabs until the user explicitly opens the terminal view).
    var hasRevealedTerminalCanvas: Bool = true

    /// Tracks an in-flight visual Agent CLI launch before its foreground process
    /// transitions out of the interactive login shell.
    var pendingVisualAgentLaunch: PendingVisualAgentLaunch? = nil

    private var visualAgentTurnJumpToken: Int = 0

    /// Hook for subclasses (such as `TerminalController`) to synchronize window
    /// chrome, titlebar toggles, and tab rail metadata when visual mode changes.
    func notifyVisualAgentPresentationDidChange() {}

    /// Presents the pre-launch Visual Agent Creation Canvas in this tab.
    func presentVisualAgentCreation(_ draft: VisualAgentCreationDraft) {
        if agentSessionDrawer != nil {
            agentSessionDrawer = nil
        }
        visualAgentPresentation = .creating(draft)
    }

    /// Presents a live Agent session in the center workspace — either inside only
    /// the target split pane (when the experimental split-pane setting is enabled
    /// and the tab is split) or full-page across the tab — while keeping the backing
    /// PTY alive and sized.
    func presentVisualAgentSession(
        record: AgentSessionRecord,
        workingDirectory: String?,
        initialSearchQuery: String = "",
        initialSearchOptions: AgentSessionSearchOptions = AgentSessionSearchOptions(),
        initialScrollToTurnID: String? = nil,
        pendingInitialPrompt: String? = nil,
        isBootstrapping: Bool = false,
        targetSurfaceID: UUID? = nil,
        experimentalSplitPaneEnabled: Bool = ExperimentalFeaturesSettings.isSplitPaneVisualAgentEnabled()
    ) {
        if agentSessionDrawer != nil {
            agentSessionDrawer = nil
        }
        if initialScrollToTurnID != nil {
            visualAgentTurnJumpToken &+= 1
        }
        let next = VisualAgentSessionBinding(
            record: record,
            workingDirectory: workingDirectory,
            initialSearchQuery: initialSearchQuery,
            initialSearchOptions: initialSearchOptions,
            initialScrollToTurnID: initialScrollToTurnID,
            initialScrollToTurnToken: visualAgentTurnJumpToken,
            pendingInitialPrompt: pendingInitialPrompt,
            isBootstrapping: isBootstrapping
        )

        let resolvedTargetSurface: Ghostty.SurfaceView? = {
            if let targetSurfaceID,
               let match = surfaceTree.first(where: { $0.id == targetSurfaceID }) {
                return match
            }
            if let rawBound = record.boundLiveSurfaceID,
               let boundUUID = UUID(uuidString: rawBound),
               let match = surfaceTree.first(where: { $0.id == boundUUID }) {
                return match
            }
            if let focusedSurface, surfaceTree.contains(focusedSurface) {
                return focusedSurface
            }
            return surfaceTree.first
        }()

        if let targetSurface = resolvedTargetSurface,
           Self.shouldPresentVisualSessionInSplitPane(
               experimentalEnabled: experimentalSplitPaneEnabled,
               isSplitTree: surfaceTree.isSplit,
               hasExistingPaneSession: paneVisualAgentSessions[targetSurface.id] != nil
           ) {
            if visualAgentPresentation != nil {
                visualAgentPresentation = nil
            }
            if focusedSurface !== targetSurface {
                focusedSurfaceDidChange(to: targetSurface)
            }
            paneVisualAgentSessions[targetSurface.id] = next
            return
        }

        if !paneVisualAgentSessions.isEmpty {
            paneVisualAgentSessions.removeAll()
        }
        visualAgentPresentation = .session(next)
    }

    /// Rebinds an active Visual Agent session presentation in place when its
    /// backing terminal switches or resets conversations (e.g. `/clear`, `/new`,
    /// or `/resume`), keeping tab chrome and split-pane state synchronized.
    func rebindVisualAgentSession(
        _ updatedRecord: AgentSessionRecord,
        forSurfaceID surfaceID: UUID? = nil
    ) {
        if let targetID = surfaceID ?? updatedRecord.boundLiveSurfaceID.flatMap(UUID.init(uuidString:)),
           var paneBinding = paneVisualAgentSessions[targetID],
           paneBinding.record != updatedRecord {
            paneBinding.record = updatedRecord
            paneVisualAgentSessions[targetID] = paneBinding
        }
        if case .session(var binding) = visualAgentPresentation {
            let matchesSurface: Bool = {
                if let lhs = binding.record.boundLiveSurfaceID,
                   let rhs = updatedRecord.boundLiveSurfaceID {
                    return lhs.caseInsensitiveCompare(rhs) == .orderedSame
                }
                if let targetID = surfaceID {
                    return binding.record.boundLiveSurfaceID?
                        .caseInsensitiveCompare(targetID.uuidString) == .orderedSame
                }
                return true
            }()
            if matchesSurface, binding.record != updatedRecord {
                binding.record = updatedRecord
                visualAgentPresentation = .session(binding)
            }
        }
    }

    /// Returns a single split pane from its Visual Agent view back to its backing
    /// Terminal surface without disturbing sibling split panes.
    func dismissPaneVisualAgentSession(forSurfaceID surfaceID: UUID, focusTerminal: Bool = true) {
        guard paneVisualAgentSessions.removeValue(forKey: surfaceID) != nil else { return }
        guard focusTerminal else { return }
        guard let target = surfaceTree.first(where: { $0.id == surfaceID }) else { return }
        let previousFocused = focusedSurface
        if focusedSurface !== target {
            focusedSurfaceDidChange(to: target)
        }
        if let window, window.isKeyWindow {
            if let previousFocused, previousFocused !== target {
                _ = previousFocused.resignFirstResponder()
                previousFocused.focusDidChange(false)
            }
            if window.firstResponder !== target {
                window.makeFirstResponder(target)
            }
            Ghostty.moveFocus(to: target, from: previousFocused !== target ? previousFocused : nil)
        }
    }

    /// Dismisses all active per-split-pane Visual Agent sessions (used when the
    /// experimental toggle is turned off).
    func dismissAllPaneVisualAgentSessions(focusTerminal: Bool = false) {
        guard !paneVisualAgentSessions.isEmpty else { return }
        paneVisualAgentSessions.removeAll()
        guard focusTerminal,
              let target = targetTerminalSurfaceForFocus,
              let window,
              window.isKeyWindow else {
            return
        }
        if window.firstResponder !== target {
            window.makeFirstResponder(target)
        }
        Ghostty.moveFocus(to: target)
    }

    /// Marks the bootstrap phase finished once the launched Agent CLI is ready.
    func markVisualAgentBootstrapCompleted(clearPendingPrompt: Bool) {
        if clearPendingPrompt {
            pendingVisualAgentLaunch = nil
        }
        guard case .session(var binding) = visualAgentPresentation else { return }
        var changed = false
        if binding.isBootstrapping {
            binding.isBootstrapping = false
            changed = true
        }
        if clearPendingPrompt, binding.pendingInitialPrompt != nil {
            binding.pendingInitialPrompt = nil
            changed = true
        }
        if changed {
            visualAgentPresentation = .session(binding)
        }
    }

    /// Marks automatic initial-prompt delivery as skipped (e.g. a blocking
    /// confirmation prompt appeared or the CLI did not reach foreground in time)
    /// so the visual canvas can roll back its optimistic initial turn safely.
    func markVisualAgentInitialPromptSkipped() {
        pendingVisualAgentLaunch = nil
        guard case .session(var binding) = visualAgentPresentation else { return }
        binding.isBootstrapping = false
        binding.pendingInitialPrompt = nil
        binding.initialPromptSkippedToken &+= 1
        visualAgentPresentation = .session(binding)
    }

    /// Reveals the live native terminal canvas for this tab (or for `surface`'s
    /// split pane when using per-pane Visual Agent sessions) and focuses `surface`.
    /// Marks `hasRevealedTerminalCanvas = true`.
    /// Streaming-only visual sessions permanently disallow switching back to Terminal.
    func showTerminalCanvas(focusing surface: Ghostty.SurfaceView? = nil) {
        guard visualAgentPresentation?.allowsSwitchingToTerminal != false else { return }
        hasRevealedTerminalCanvas = true
        let wasShowingVisual = visualAgentPresentation != nil
        if wasShowingVisual {
            visualAgentPresentation = nil
        }
        let target = surface ?? focusedSurface ?? surfaceTree.root?.leftmostLeaf()
        let previousFocused = focusedSurface
        if let target, paneVisualAgentSessions[target.id] != nil {
            paneVisualAgentSessions.removeValue(forKey: target.id)
        }
        if let target, focusedSurface !== target {
            focusedSurfaceDidChange(to: target)
        }
        embeddedToolDeck?.selectTerminal(focusSurface: surface)
        syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)

        if let target, let window, window.isKeyWindow {
            if let previousFocused, previousFocused !== target {
                _ = previousFocused.resignFirstResponder()
                previousFocused.focusDidChange(false)
            }
            if window.firstResponder !== target {
                window.makeFirstResponder(target)
            }
            Ghostty.moveFocus(to: target, from: previousFocused !== target ? previousFocused : nil)
        }
    }

    /// Resolves the live Agent session currently running in this tab (if any) so
    /// the user can switch from Terminal Mode into full-page Visual Agent Mode.
    func resolveLiveVisualAgentRecord() -> (record: AgentSessionRecord, workingDirectory: String?)? {
        let targetSurface = focusedSurface ?? surfaceTree.first
        let fallbackCwd = WorkspaceTargetResolver.canonicalLocalDirectoryPath(
            for: targetSurface,
            deferredWorkingDirectory: (self as? TerminalController)?.deferredWorkingDirectory
        )

        if let binding = AgentSessionActions.binding(for: self) {
            let surfaceID = binding.surface.id.uuidString
            if let match = AdeckHUDManager.shared.session(forSurfaceId: surfaceID),
               AgentSessionActions.isLiveForegroundSession(surface: binding.surface, session: match.session) {
                let liveRecord = AgentSessionRecord(
                    hookSession: match.session,
                    sessionId: match.sessionId,
                    liveSurfaceID: surfaceID
                )
                let cached = AgentSessionScanner.cachedSession(
                    source: liveRecord.source,
                    sessionID: liveRecord.id
                )
                let resolved = CurrentAgentResolver.displayRecord(
                    live: liveRecord,
                    recorded: cached
                ) ?? liveRecord
                return (resolved, binding.cwd ?? fallbackCwd)
            }
        }

        if let surface = targetSurface,
           let model = surface.surfaceModel,
           !surface.processExited {
            let fgResolution = CLIProcessResolver.currentAgentResolution(
                activeHookSource: nil,
                activeHookPID: nil,
                foregroundPID: model.foregroundPID,
                foregroundExecutablePath: model.foregroundExecutablePath
            )
            if let fgSource = fgResolution?.source {
                let source = AgentSessionRecord.source(forSessionSource: fgSource)
                let surfaceUUID = surface.id.uuidString
                if AdeckHUDManager.shared.isSurfaceConversationCleared(surfaceUUID) {
                    return (
                        AgentSessionRecord.pendingLiveSurface(source: source, surfaceID: surfaceUUID),
                        fallbackCwd
                    )
                }
                let foregroundProcesses: [Ghostty.Surface.ProcessIdentity] = {
                    guard let fgPID = model.foregroundPID, fgPID > 0 else { return [] }
                    return Ghostty.Surface.processIdentitiesByGroup([fgPID])[fgPID] ?? []
                }()
                let extracted = AgentLaunchFlagsExtractor.extract(from: foregroundProcesses)
                let restored = surface.restoredAgentSession
                let fallback = CurrentAgentResolver.resolveForegroundFallbackRecord(
                    source: source,
                    surfaceID: surfaceUUID,
                    extractedInvocation: extracted,
                    restoredAgentID: restored?.agentID,
                    restoredSessionID: restored?.sessionID,
                    restoredTitle: nil,
                    directorySessions: [],
                    cachedSessionLookup: { src, sid in
                        AgentSessionScanner.cachedSession(source: src, sessionID: sid)
                    }
                )
                if let record = fallback.record {
                    return (record, fallbackCwd)
                }
            }
        }

        if let pending = pendingVisualAgentLaunch, !pending.isExpired {
            let source = AgentSessionRecord.source(forSessionSource: pending.sourceID)
            let record = AgentSessionRecord.pendingLiveSurface(
                source: source,
                surfaceID: pending.surfaceID
            )
            return (record, pending.workingDirectory)
        }

        return nil
    }

    /// Titlebar toggle visibility for this tab (reflecting the currently focused
    /// split pane when per-pane Visual Agent sessions are active).
    var visualAgentTitlebarToggleMode: VisualAgentTitlebarToggleMode {
        if let presentation = visualAgentPresentation {
            return VisualAgentClosePolicy.showsTerminalButton(for: presentation)
                ? .canSwitchToTerminal
                : .hidden
        }
        if let targetID = (focusedSurface ?? surfaceTree.first)?.id,
           paneVisualAgentSessions[targetID] != nil {
            return .canSwitchToTerminal
        }
        return resolveLiveVisualAgentRecord() != nil ? .canSwitchToVisual : .hidden
    }

    /// Toggles between Visual Agent View and native Terminal View for tabs (or
    /// the focused split pane when experimental split-pane switching is enabled)
    /// bound to a live Agent session.
    @discardableResult
    func toggleVisualAgentAndTerminal() -> Bool {
        if let presentation = visualAgentPresentation {
            guard VisualAgentClosePolicy.showsTerminalButton(for: presentation) else {
                return false
            }
            showTerminalCanvas()
            return true
        }
        if let target = focusedSurface ?? surfaceTree.first,
           paneVisualAgentSessions[target.id] != nil {
            dismissPaneVisualAgentSession(forSurfaceID: target.id, focusTerminal: true)
            return true
        }
        guard let live = resolveLiveVisualAgentRecord() else {
            return false
        }
        presentVisualAgentSession(
            record: live.record,
            workingDirectory: live.workingDirectory,
            targetSurfaceID: (focusedSurface ?? surfaceTree.first)?.id
        )
        return true
    }

    func presentAgentSessionDrawer(_ presentation: AgentSessionDrawerPresentation) {
        var next = presentation
        if next.initialScrollToTurnID != nil {
            agentSessionDrawerTurnJumpToken &+= 1
            next.initialScrollToTurnToken = agentSessionDrawerTurnJumpToken
        }
        if let existing = agentSessionDrawer, existing.id == next.id {
            agentSessionDrawer = next
            if !next.initialSearchQuery.isEmpty {
                NotificationCenter.default.post(
                    name: AgentSessionDetailSearchUpdate.notificationName,
                    object: nil,
                    userInfo: [
                        AgentSessionDetailSearchUpdate.sessionIDKey: next.id,
                        AgentSessionDetailSearchUpdate.queryKey: next.initialSearchQuery,
                        AgentSessionDetailSearchUpdate.optionsKey: next.initialSearchOptions,
                    ]
                )
            }
            return
        }
        withAnimation(.spring(response: 0.24, dampingFraction: 0.92)) {
            agentSessionDrawer = next
        }
    }

    func dismissAgentSessionDrawer() {
        withAnimation(.easeInOut(duration: 0.18)) {
            agentSessionDrawer = nil
        }
    }

    /// Surface identifiers used by the lightweight title metadata store.
    var titleMetadataSurfaceIDs: [UUID] {
        allManagedSurfaces.map(\.id)
    }

    /// True when any surface in this controller currently has an active bell.
    @Published private(set) var bell: Bool = false

    /// True when any surface in this controller has a pending, unseen agent
    /// event (e.g. an agent awaiting confirmation). Drives the per-tab
    /// attention dot in the vertical tab rail.
    @MainActor
    var hasAgentAttention: Bool {
        for surface in surfaceTree {
            if Ghostty.AgentAttentionCenter.shared.contains(surface.id) {
                return true
            }
        }
        return false
    }

    /// Whether the terminal surface should focus when the mouse is over it.
    var focusFollowsMouse: Bool {
        self.derivedConfig.focusFollowsMouse
    }

    /// Non-nil when an alert is active so we don't overlap multiple.
    private var alert: NSAlert?

    /// The clipboard confirmation window, if shown.
    private var clipboardConfirmation: ClipboardConfirmationController?

    /// Fullscreen state management.
    private(set) var fullscreenStyle: FullscreenStyle?

    /// Event monitor (see individual events for why)
    private var eventMonitor: Any?

    /// True once the window is closing and terminal resources should no longer
    /// be treated as live UI. AppKit can retain closed windows/controllers, so
    /// this lets subclasses avoid close recursion while we release surfaces.
    private(set) var isClosingWindow: Bool = false

    /// The previous frame information from the window
    private var savedFrame: SavedFrame?

    /// Cache previously applied appearance to avoid unnecessary updates
    private var appliedColorScheme: ghostty_color_scheme_e?

    /// The configuration derived from the Ghostty config so we don't need to rely on references.
    private var derivedConfig: DerivedConfig

    /// Track whether background is forced opaque (true) or using config transparency (false)
    var isBackgroundOpaque: Bool = false

    /// The cancellables related to our focused surface.
    private var focusedSurfaceCancellables: Set<AnyCancellable> = []

    /// Cancellable for aggregating bell state across all surfaces in this controller.
    private var bellStateCancellable: AnyCancellable?

    /// Cancellable for clipboard confirmation requests from surfaces in this controller.
    private var clipboardConfirmationCancellable: AnyCancellable?

    /// An override title for the tab/window set by the user via prompt_tab_title.
    /// When set, this takes precedence over the computed title from the terminal.
    var titleOverride: String? {
        didSet { applyTitleToWindow() }
    }

    /// A restored title to display while terminal surfaces are still deferred.
    var deferredWindowTitle: String? { nil }

    /// The last computed title from the focused surface (without the override).
    private var lastComputedTitle: String = "👻"

    /// The time that undo/redo operations that contain running ptys are valid for.
    var undoExpiration: Duration {
        ghostty.config.undoTimeout
    }

    /// The undo manager for this controller is the undo manager of the window,
    /// which we set via the delegate method.
    override var undoManager: ExpiringUndoManager? {
        // This should be set via the delegate method windowWillReturnUndoManager
        if let result = window?.undoManager as? ExpiringUndoManager {
            return result
        }

        // If the window one isn't set, we fallback to our global one.
        if let appDelegate = NSApplication.shared.delegate as? AppDelegate {
            return appDelegate.undoManager
        }

        return nil
    }

    struct SavedFrame {
        let window: NSRect
        let screen: NSRect
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported for this view")
    }

    init(_ ghostty: Ghostty.App,
         baseConfig base: Ghostty.SurfaceConfiguration? = nil,
         surfaceTree tree: SplitTree<Ghostty.SurfaceView>? = nil
    ) {
        self.ghostty = ghostty
        self.derivedConfig = DerivedConfig(ghostty.config)

        super.init(window: nil)

        // Initialize our initial surface.
        guard let ghostty_app = ghostty.app else { preconditionFailure("app must be loaded") }
        self.surfaceTree = tree ?? .init(view: Ghostty.SurfaceView(ghostty_app, baseConfig: base))
        Self.updateSurfaceControllers(self, from: .init(), to: surfaceTree)

        // Setup our bell state for the window
        setupBellNotificationPublisher()
        setupClipboardConfirmationPublisher()

        // Setup our notifications for behaviors
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(didChangeScreenParametersNotification),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(ghosttyConfigDidChangeBase(_:)),
            name: .ghosttyConfigDidChange,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(ghosttyCommandPaletteDidToggle(_:)),
            name: .ghosttyCommandPaletteDidToggle,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(ghosttyMaximizeDidToggle(_:)),
            name: .ghosttyMaximizeDidToggle,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(inactiveTerminalRenderingSettingDidChange(_:)),
            name: TerminalRenderingSettings.didChangeNotification,
            object: nil)

        // Splits
        center.addObserver(
            self,
            selector: #selector(ghosttyDidCloseSurface(_:)),
            name: Ghostty.Notification.ghosttyCloseSurface,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(ghosttyDidNewSplit(_:)),
            name: Ghostty.Notification.ghosttyNewSplit,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(ghosttyDidEqualizeSplits(_:)),
            name: Ghostty.Notification.didEqualizeSplits,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(ghosttyDidFocusSplit(_:)),
            name: Ghostty.Notification.ghosttyFocusSplit,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(ghosttyDidToggleSplitZoom(_:)),
            name: Ghostty.Notification.didToggleSplitZoom,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(ghosttyDidResizeSplit(_:)),
            name: Ghostty.Notification.didResizeSplit,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(ghosttyDidPresentTerminal(_:)),
            name: Ghostty.Notification.ghosttyPresentTerminal,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(ghosttySurfaceDragEndedNoTarget(_:)),
            name: .ghosttySurfaceDragEndedNoTarget,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(agentSessionStateDidChange(_:)),
            name: .agentSessionStateDidChange,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(ghosttyCommandDidFinish(_:)),
            name: .ghosttyCommandDidFinish,
            object: nil)

        // Listen for local events that we need to know of outside of
        // single surface handlers.
        self.eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.flagsChanged]
        ) { [weak self] event in self?.localEventHandler(event) }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        undoManager?.removeAllActions(withTarget: self)
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
    }

    /// Release heavyweight terminal resources at the window-close boundary.
    ///
    /// Closed AppKit/SwiftUI windows may stay retained in `NSApp.windows`.
    /// Leaving their `SurfaceView`s attached keeps IOSurface/IOAccelerator
    /// allocations alive even though the user no longer has a visible terminal.
    func prepareForWindowClose() {
        guard !isClosingWindow else { return }
        isClosingWindow = true

        NotificationCenter.default.removeObserver(self)

        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }

        focusedSurfaceCancellables.removeAll()
        restoreFirstResponderOnNextKey = false
        bellStateCancellable = nil
        rightSidebarVisibilityCancellable = nil
        clipboardConfirmation = nil
        paneVisualAgentSessions.removeAll()
        focusedSurface = nil
        surfaceTree = .init()
    }

    /// Opt this controller into the app-wide right-sidebar expansion state.
    /// Normal terminal windows call this after initialization; Quick Terminal
    /// intentionally keeps its sidebar disabled.
    func useGlobalRightSidebarVisibility() {
        rightSidebarVisibilityCancellable = RightSidebarVisibility.shared.$isExpanded
            .removeDuplicates()
            .sink { [weak self] isExpanded in
                self?.rightSidebarIsExpanded = isExpanded
            }
    }

    // MARK: Methods

    /// Finds the controller whose split tree owns the given surface.
    ///
    /// A surface's `window` can briefly be nil or point at its previous window
    /// while AppKit is attaching or moving a native tab. Callers performing
    /// lifecycle operations must use tree ownership rather than that transient
    /// view relationship.
    static func controller(owning surface: Ghostty.SurfaceView) -> BaseTerminalController? {
        if let controller = surfaceControllers.object(forKey: surface),
           controller.ownsManagedSurface(surface) {
            return controller
        }

        if let controller = surface.window?.windowController as? BaseTerminalController,
           controller.ownsManagedSurface(surface) {
            return controller
        }

        return NSApp.windows
            .compactMap { $0.windowController as? BaseTerminalController }
            .first { $0.ownsManagedSurface(surface) }
    }

    private static func updateSurfaceControllers(
        _ controller: BaseTerminalController,
        from oldTree: SplitTree<Ghostty.SurfaceView>,
        to newTree: SplitTree<Ghostty.SurfaceView>
    ) {
        for surface in oldTree where !newTree.contains(surface) {
            if surfaceControllers.object(forKey: surface) === controller {
                surfaceControllers.removeObject(forKey: surface)
            }
        }

        for surface in newTree {
            surfaceControllers.setObject(controller, forKey: surface)
        }
    }

    /// Create a new split.
    @discardableResult
    func newSplit(
        at oldView: Ghostty.SurfaceView,
        direction: SplitTree<Ghostty.SurfaceView>.NewDirection,
        baseConfig config: Ghostty.SurfaceConfiguration? = nil
    ) -> Ghostty.SurfaceView? {
        // We can only create new splits for surfaces in our tree.
        guard surfaceTree.root?.node(view: oldView) != nil else { return nil }

        // Create a new surface view
        guard let ghostty_app = ghostty.app else { return nil }
        let newView = Ghostty.SurfaceView(ghostty_app, baseConfig: config)

        // Do the split
        let newTree: SplitTree<Ghostty.SurfaceView>
        do {
            newTree = try surfaceTree.inserting(
                view: newView,
                at: oldView,
                direction: direction)
        } catch {
            // If splitting fails for any reason (it should not), then we just log
            // and return. The new view we created will be deinitialized and its
            // no big deal.
            Ghostty.logger.warning("failed to insert split: \(error, privacy: .public)")
            return nil
        }

        if ExperimentalFeaturesSettings.isSplitPaneVisualAgentEnabled(),
           case .session(let existingBinding) = visualAgentPresentation {
            visualAgentPresentation = nil
            paneVisualAgentSessions[oldView.id] = existingBinding
        }

        replaceSurfaceTree(
            newTree,
            moveFocusTo: newView,
            moveFocusFrom: oldView,
            undoAction: "New Split")

        return newView
    }

    /// Standalone terminal controllers can override this to start deferred restoration.
    func restorationPlaceholderDidAppear() {}
    func restorationPlaceholderDidDisappear() {}

    /// Move focus to a surface view.
    func focusSurface(_ view: Ghostty.SurfaceView) {
        // Check if target surface is in our tree
        guard surfaceTree.contains(view) else { return }

        // Exit any inline AdeckDaemon Bot overlay or embedded tool tab covering
        // this window/tab group before activating the target terminal surface.
        let targetWindow = view.window ?? window
        if let targetWindow {
            AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: targetWindow)
            AdeckDaemonRailWorkspaceStore.shared.closeHistoryPage(for: targetWindow)
        }
        embeddedToolDeck?.selectTerminal(focusSurface: view)

        // Move focus to the target surface and activate the window/app
        DispatchQueue.main.async {
            if let targetWindow = view.window ?? self.window {
                if targetWindow.isMiniaturized {
                    targetWindow.deminiaturize(nil)
                }
                if let tabGroup = targetWindow.tabGroup, tabGroup.selectedWindow !== targetWindow {
                    tabGroup.selectedWindow = targetWindow
                }
                targetWindow.makeKeyAndOrderFront(nil)
            }
            Ghostty.moveFocus(to: view)
            if !NSApp.isActive {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    /// Restore the focused surface subscription immediately, then make the
    /// surface first responder once SwiftUI has attached it to this window.
    func restoreFocusedSurface(_ surface: Ghostty.SurfaceView, attempts: Int = 0) {
        guard surfaceTree.contains(surface), !isClosingWindow else { return }

        if attempts == 0 {
            restoreFirstResponderOnNextKey = false
            focusedSurfaceDidChange(to: surface)
        }

        let delay: DispatchTime
        if attempts == 0 {
            delay = .now()
        } else if attempts > 40 {
            restoreFirstResponderOnNextKey = true
            return
        } else {
            delay = .now() + .milliseconds(50)
        }

        DispatchQueue.main.asyncAfter(deadline: delay) { [weak self, weak surface] in
            guard let self, let surface, !self.isClosingWindow,
                  let window = self.window else { return }
            guard let surfaceWindow = surface.window else {
                self.restoreFocusedSurface(surface, attempts: attempts + 1)
                return
            }
            guard surfaceWindow === window else { return }
            if let tabGroup = window.tabGroup, tabGroup.selectedWindow !== window {
                self.pendingExplicitTabSwitchFocus = false
                self.restoreFirstResponderOnNextKey = true
                return
            }

            let preserveProtected = !self.consumePendingExplicitTabSwitchFocus()
            guard window.isKeyWindow,
                  !self.isTerminalCoveredByToolTab,
                  !surface.isHiddenOrHasHiddenAncestor,
                  (!preserveProtected || !(window.firstResponder is NSText)) else {
                if !preserveProtected {
                    self.pendingExplicitTabSwitchFocus = true
                }
                self.restoreFirstResponderOnNextKey = true
                return
            }
            if let current = window.firstResponder as? Ghostty.SurfaceView,
               current !== surface, self.surfaceTree.contains(current) {
                self.restoreFirstResponderOnNextKey = false
                return
            }
            self.restoreFirstResponderOnNextKey = false
            window.makeFirstResponder(surface)
            self.syncFocusToSurfaceTree()
            // Presentation belongs to the user's tab selection, never an asynchronous focus callback.
        }
    }

    func restorePendingFirstResponderIfNeeded() {
        guard restoreFirstResponderOnNextKey, let focusedSurface else { return }
        restoreFocusedSurface(focusedSurface)
    }

    /// Called when the surfaceTree variable changed.
    ///
    /// Subclasses should call super first.
    func surfaceTreeDidChange(from: SplitTree<Ghostty.SurfaceView>, to: SplitTree<Ghostty.SurfaceView>) {
        for surfaceView in from where !to.contains(surfaceView) {
            cancelPendingClipboardConfirmation(for: surfaceView)
        }

        if !paneVisualAgentSessions.isEmpty {
            let liveIDs = Set(to.map(\.id))
            let pruned = paneVisualAgentSessions.filter { liveIDs.contains($0.key) }
            if pruned.count != paneVisualAgentSessions.count {
                paneVisualAgentSessions = pruned
            }
        }

        // If our surface tree becomes empty then we have no focused surface.
        if to.isEmpty {
            focusedSurface = nil
        }
        syncSurfaceTreeOcclusionState()
    }

    /// Synchronously clears unseen per-tab status indicators (`bell`, OSC
    /// `unseenAgentCompletion`, `AgentAttentionCenter`, and hook-tracked
    /// `hasUnseenCompletion`) for all visible surfaces in this tab when the user
    /// explicitly selects or views this tab (including Visual Agent and split panes).
    func acknowledgeVisibleTabAlertsForViewing(assumingActiveApp: Bool = false) {
        guard let window else { return }
        let isBotCoveringTerminal = AdeckDaemonRailWorkspaceStore.shared.presentedConversationID(for: window) != nil
            && AdeckDaemonRailWorkspaceStore.shared.isPresentingGraphicalOnly(for: window)
        guard !isBotCoveringTerminal, !isTerminalCoveredByToolTab else { return }

        let liveSurfaces = Array(surfaceTree)
        guard !liveSurfaces.isEmpty else { return }

        for surface in liveSurfaces {
            surface.clearUnseenAlertsForViewing()
        }
        if bell {
            bell = false
            NotificationCenter.default.post(
                name: .terminalWindowBellDidChangeNotification,
                object: self,
                userInfo: [Notification.Name.terminalWindowHasBellKey: false]
            )
        }

        let surfaceIds = liveSurfaces.map { $0.id.uuidString }
        let activeSurfaceID = (focusedSurface ?? liveSurfaces.first)?.id.uuidString
        AdeckHUDManager.shared.updateTerminalFocus(
            focusedSurfaceId: activeSurfaceID,
            surfaceIds: surfaceIds,
            visibleSurfaceIds: surfaceIds,
            forceActiveApp: assumingActiveApp
        )
    }

    /// Update all surfaces with the focus state. This ensures that libghostty has an accurate view about
    /// what surface is focused. This must be called whenever a surface OR window changes focus.
    func syncFocusToSurfaceTree() {
        let terminalHiddenBehindOverlay = isTerminalCoveredByToolTab
        var newlyFocused: Ghostty.SurfaceView?
        for surfaceView in surfaceTree {
            // Our focus state requires that this window is key and our currently
            // focused surface is visible, uncovered, and the first responder.
            let focused: Bool = (window?.isKeyWindow ?? false) &&
                !terminalHiddenBehindOverlay &&
                !isPaneShowingVisualAgent(surfaceView.id) &&
                !surfaceView.isHiddenOrHasHiddenAncestor &&
                surfaceView == focusedSurface &&
                surfaceView.isFirstResponder
            surfaceView.focusDidChange(focused)
            if focused { newlyFocused = surfaceView }
        }

        let isKeyWindow = window?.isKeyWindow ?? false
        let presentingBotID = isKeyWindow
            ? AdeckDaemonRailWorkspaceStore.shared.presentedConversationID(for: window)
            : nil
        let isBotCoveringTerminal = presentingBotID != nil
            && AdeckDaemonRailWorkspaceStore.shared.isPresentingGraphicalOnly(for: window)
        let isViewingTabContent = isKeyWindow && !isBotCoveringTerminal && !terminalHiddenBehindOverlay
        let hadPendingTabAlerts = isViewingTabContent && NSApp.isActive && (
            bell || hasAgentAttention || TabGroupTabsStore.hasUnseenCompletion(for: self)
        )

        if isViewingTabContent && NSApp.isActive {
            for surfaceView in surfaceTree {
                surfaceView.clearUnseenAlertsForViewing()
            }
            if bell {
                bell = false
                NotificationCenter.default.post(
                    name: .terminalWindowBellDidChangeNotification,
                    object: self,
                    userInfo: [Notification.Name.terminalWindowHasBellKey: false]
                )
            }
        }

        let activeFocusSurface = isViewingTabContent
            ? (newlyFocused ?? focusedSurface ?? surfaceTree.first)
            : nil
        let visibleIds = isViewingTabContent
            ? surfaceTree.map { $0.id.uuidString }
            : []
        AdeckHUDManager.shared.updateTerminalFocus(
            focusedSurfaceId: activeFocusSurface?.id.uuidString,
            surfaceIds: surfaceTree.map { $0.id.uuidString },
            visibleSurfaceIds: visibleIds
        )
        if isKeyWindow {
            AdeckHUDManager.shared.updateVisibleBotConversation(id: presentingBotID)
        }
        if hadPendingTabAlerts, let window {
            (self as? TerminalController)?.tabsModel?.prepareForPresentation(selectedWindow: window)
        }

        if let newlyFocused {
            presentPendingClipboardConfirmation(for: newlyFocused)
        }
    }

    // Call this whenever the frame changes
    private func windowFrameDidChange() {
        // We need to update our saved frame information in case of monitor
        // changes (see didChangeScreenParameters notification).
        savedFrame = nil
        guard let window, let screen = window.screen else { return }
        savedFrame = .init(window: window.frame, screen: screen.visibleFrame)
    }

    func confirmCloseAsync(
        messageText: String,
        informativeText: String,
        confirmButtonTitle: String = "Close",
    ) async -> NSApplication.ModalResponse? {
        // If we already have an alert, we need to wait for that one.
        guard alert == nil else { return nil }

        // If there is no window to attach the modal then we assume success
        // since we'll never be able to show the modal.
        guard let window else {
            return .OK
        }

        // If we need confirmation by any, show one confirmation for all windows
        // in the tab group.
        let alert = NSAlert()
        alert.messageText = messageText
        alert.informativeText = informativeText
        alert.addButton(withTitle: confirmButtonTitle)
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.alertStyle = .warning
        // Store our alert so we only ever show one.
        self.alert = alert
        defer {
            // This is important so that we avoid losing focus when Stage
            // Manager is used (#8336)
            alert.window.orderOut(nil)
            self.alert = nil
        }
        return await alert.beginSheetModal(for: window)
    }

    func confirmClose(
        messageText: String,
        informativeText: String,
        confirmButtonTitle: String = String(localized: "Close"),
        completion: @escaping () -> Void
    ) {
        Task {
            guard let response = await confirmCloseAsync(messageText: messageText, informativeText: informativeText, confirmButtonTitle: confirmButtonTitle) else {
                completion()
                return
            }
            if [.alertFirstButtonReturn, .OK].contains(response) {
                completion()
            }
        }
    }

    /// Prompt the user to change the tab/window title.
    func promptTabTitle() {
        guard let window else { return }

        let alert = NSAlert()
        alert.messageText = String(localized: "Change Tab Title")
        alert.informativeText = String(localized: "Leave blank to restore the default.")
        alert.alertStyle = .informational

        let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 250, height: 24))
        textField.stringValue = titleOverride ?? window.title
        alert.accessoryView = textField

        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        alert.window.initialFirstResponder = textField

        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .alertFirstButtonReturn else { return }

            let newTitle = textField.stringValue
            if newTitle.isEmpty {
                self.titleOverride = nil
            } else {
                self.titleOverride = newTitle
            }
        }
        DispatchQueue.main.async {
            alert.window.makeFirstResponder(textField)
            textField.selectText(nil)
        }
    }

    /// Close a surface from a view.
    func closeSurface(
        _ view: Ghostty.SurfaceView,
        withConfirmation: Bool = true
    ) {
        guard let node = surfaceTree.root?.node(view: view) else { return }
        closeSurface(node, withConfirmation: withConfirmation)
    }

    /// Close a surface node (which may contain splits), requesting confirmation if necessary.
    ///
    /// This will also insert the proper undo stack information in.
    func closeSurface(
        _ node: SplitTree<Ghostty.SurfaceView>.Node,
        withConfirmation: Bool = true
    ) {
        // This node must be part of our tree
        guard surfaceTree.contains(node) else { return }

        // If the child process is not alive, then we exit immediately
        guard withConfirmation else {
            removeSurfaceNode(node)
            return
        }

        // Confirm close. We use an NSAlert instead of a SwiftUI confirmationDialog
        // due to SwiftUI bugs (see Ghostty #560). To repeat from #560, the bug is that
        // confirmationDialog allows the user to Cmd-W close the alert, but when doing
        // so SwiftUI does not update any of the bindings to note that window is no longer
        // being shown, and provides no callback to detect this.
        confirmClose(
            messageText: String(localized: "Close Terminal?"),
            informativeText: String(localized: "The terminal still has a running process. If you close the terminal the process will be killed.")
        ) { [weak self] in
            if let self {
                self.removeSurfaceNode(node)
            }
        }
    }

    // MARK: Split Tree Management

    /// Find the next surface to focus when a node is being closed.
    /// Goes to previous split unless we're the leftmost leaf, then goes to next.
    private func findNextFocusTargetAfterClosing(node: SplitTree<Ghostty.SurfaceView>.Node) -> Ghostty.SurfaceView? {
        guard let root = surfaceTree.root else { return nil }

        // If we're the leftmost, then we move to the next surface after closing.
        // Otherwise, we move to the previous.
        if root.leftmostLeaf() == node.leftmostLeaf() {
            return surfaceTree.focusTarget(for: .next, from: node)
        } else {
            return surfaceTree.focusTarget(for: .previous, from: node)
        }
    }

    /// Remove a node from the surface tree and move focus appropriately.
    ///
    /// This also updates the undo manager to support restoring this node.
    ///
    /// This does no confirmation and assumes confirmation is already done.
    private func removeSurfaceNode(_ node: SplitTree<Ghostty.SurfaceView>.Node) {
        // Move focus if the closed surface was focused and we have a next target
        let nextFocus: Ghostty.SurfaceView? = if node.contains(
            where: { $0 == focusedSurface }
        ) {
            findNextFocusTargetAfterClosing(node: node)
        } else {
            nil
        }

        replaceSurfaceTree(
            surfaceTree.removing(node),
            // When a non-focused surface is removed and this window stays as the key window,
            // we should refocus the `focusedSurface` to make sure the window's firstResponder remains as it is.
            //
            // This is a weird workaround, since `resignFirstResponder` wasn't called on `focusedSurface` after drag,
            // but the first responder became the window itself.
            moveFocusTo: nextFocus ?? focusedSurface,
            undoAction: "Close Terminal"
        )
    }

    /// Detach a surface from this controller so it can be reinserted elsewhere.
    ///
    /// Returns a new single-surface split tree containing the detached surface,
    /// or nil if the surface is not part of this controller or it is already the
    /// only terminal in the tab. This is used by the vertical tab rail drop
    /// target to turn an existing split pane into its own tab without creating a
    /// separate window.
    func detachSurfaceForNewTab(
        _ view: Ghostty.SurfaceView,
        undoAction: String = "Move Split to Tab"
    ) -> SplitTree<Ghostty.SurfaceView>? {
        guard let node = surfaceTree.root?.node(view: view) else { return nil }

        // A single-pane tab is already represented by a tab/window, so there is
        // nothing meaningful to detach into a new tab.
        guard surfaceTree.isSplit else { return nil }

        let oldFocusedSurface = focusedSurface
        if focusedSurface == view {
            focusedSurface = findNextFocusTargetAfterClosing(node: node)
        }

        replaceSurfaceTree(
            surfaceTree.removing(node),
            moveFocusFrom: oldFocusedSurface,
            undoAction: undoAction)

        return SplitTree<Ghostty.SurfaceView>(view: view)
    }

    func replaceSurfaceTree(
        _ newTree: SplitTree<Ghostty.SurfaceView>,
        moveFocusTo newView: Ghostty.SurfaceView? = nil,
        moveFocusFrom oldView: Ghostty.SurfaceView? = nil,
        undoAction: String? = nil
    ) {
        // Setup our new split tree
        let oldTree = surfaceTree
        surfaceTree = newTree
        if let newView {
            DispatchQueue.main.async {
                Ghostty.moveFocus(to: newView, from: oldView)
            }
        }

        // Setup our undo
        guard let undoManager else { return }
        if let undoAction {
            undoManager.setActionName(undoAction)
        }

        undoManager.registerUndo(
            withTarget: self,
            expiresAfter: undoExpiration
        ) { target in
            target.surfaceTree = oldTree
            if let oldView {
                DispatchQueue.main.async {
                    Ghostty.moveFocus(to: oldView, from: target.focusedSurface)
                }
            }

            undoManager.registerUndo(
                withTarget: target,
                expiresAfter: target.undoExpiration
            ) { target in
                target.replaceSurfaceTree(
                    newTree,
                    moveFocusTo: newView,
                    moveFocusFrom: target.focusedSurface,
                    undoAction: undoAction)
            }
        }
    }

    // MARK: Notifications

    @objc private func didChangeScreenParametersNotification(_ notification: Notification) {
        // If we have a window that is visible and it is outside the bounds of the
        // screen then we clamp it back to within the screen.
        guard let window else { return }
        guard window.isVisible else { return }

        // We ignore fullscreen windows because macOS automatically resizes
        // those back to the fullscreen bounds.
        guard !window.styleMask.contains(.fullScreen) else { return }

        guard let screen = window.managedSizingScreen else { return }
        var newFrame = TerminalWindowGeometry.constrained(window.frame, to: screen.visibleFrame)

        // Preserve intentional off-screen placement on each axis, but repair
        // every edge when the previous frame was within its display.
        if let savedFrame {
            if savedFrame.window.minX < savedFrame.screen.minX ||
                savedFrame.window.maxX > savedFrame.screen.maxX {
                newFrame.origin.x = window.frame.origin.x
            }
            if savedFrame.window.minY < savedFrame.screen.minY ||
                savedFrame.window.maxY > savedFrame.screen.maxY {
                newFrame.origin.y = window.frame.origin.y
            }
        }
        if newFrame != window.frame {
            window.setFrame(newFrame, display: true)
        }
    }

    @objc private func ghosttyConfigDidChangeBase(_ notification: Notification) {
        // We only care if the configuration is a global configuration, not a
        // surface-specific one.
        guard notification.object == nil else { return }

        // Get our managed configuration object out
        guard let config = notification.userInfo?[
            Notification.Name.GhosttyConfigChangeKey
        ] as? Ghostty.Config else { return }

        // Update our derived config
        self.derivedConfig = DerivedConfig(config)
    }

    @objc private func ghosttyCommandPaletteDidToggle(_ notification: Notification) {
        guard let surfaceView = notification.object as? Ghostty.SurfaceView else { return }
        guard surfaceTree.contains(surfaceView) else { return }
        toggleCommandPalette(nil)
    }

    @objc private func ghosttyMaximizeDidToggle(_ notification: Notification) {
        guard let window else { return }
        guard let surfaceView = notification.object as? Ghostty.SurfaceView else { return }
        guard surfaceTree.contains(surfaceView) else { return }
        window.zoom(nil)
    }

    @objc private func ghosttyDidCloseSurface(_ notification: Notification) {
        guard let target = notification.object as? Ghostty.SurfaceView else { return }
        let processAlive = (notification.userInfo?["process_alive"] as? Bool) ?? false
        if let node = surfaceTree.root?.node(view: target) {
            closeSurface(node, withConfirmation: processAlive)
        } else if ownsManagedSurface(target) {
            handleExternalSurfaceClose(target, processAlive: processAlive)
        }
    }

    @objc private func ghosttyDidNewSplit(_ notification: Notification) {
        // The target must be within our tree
        guard let oldView = notification.object as? Ghostty.SurfaceView else { return }
        guard surfaceTree.root?.node(view: oldView) != nil else { return }

        // Notification must contain our base config
        let configAny = notification.userInfo?[Ghostty.Notification.NewSurfaceConfigKey]
        let config = configAny as? Ghostty.SurfaceConfiguration

        // Determine our desired direction
        guard let directionAny = notification.userInfo?["direction"] else { return }
        guard let direction = directionAny as? ghostty_action_split_direction_e else { return }
        let splitDirection: SplitTree<Ghostty.SurfaceView>.NewDirection
        switch direction {
        case GHOSTTY_SPLIT_DIRECTION_RIGHT: splitDirection = .right
        case GHOSTTY_SPLIT_DIRECTION_LEFT: splitDirection = .left
        case GHOSTTY_SPLIT_DIRECTION_DOWN: splitDirection = .down
        case GHOSTTY_SPLIT_DIRECTION_UP: splitDirection = .up
        default: return
        }

        newSplit(at: oldView, direction: splitDirection, baseConfig: config)
    }

    @objc private func ghosttyDidEqualizeSplits(_ notification: Notification) {
        guard let target = notification.object as? Ghostty.SurfaceView else { return }

        // Check if target surface is in current controller's tree
        guard surfaceTree.contains(target) else { return }

        // Equalize the splits
        surfaceTree = surfaceTree.equalized()
    }

    @objc private func ghosttyDidFocusSplit(_ notification: Notification) {
        // The target must be within our tree
        guard let target = notification.object as? Ghostty.SurfaceView else { return }
        guard surfaceTree.root?.node(view: target) != nil else { return }

        // Get the direction from the notification
        guard let directionAny = notification.userInfo?[Ghostty.Notification.SplitDirectionKey] else { return }
        guard let direction = directionAny as? Ghostty.SplitFocusDirection else { return }

        // Find the node for the target surface
        guard let targetNode = surfaceTree.root?.node(view: target) else { return }

        // Find the next surface to focus
        guard let nextSurface = surfaceTree.focusTarget(for: direction.toSplitTreeFocusDirection(), from: targetNode) else {
            return
        }

        focusSplitTarget(nextSurface, from: target)
    }

    /// Focuses a specific split surface within this controller's `surfaceTree`,
    /// honoring `splitPreserveZoom` when a split is currently zoomed.
    func focusSplitTarget(_ nextSurface: Ghostty.SurfaceView, from previousSurface: Ghostty.SurfaceView? = nil) {
        guard surfaceTree.contains(nextSurface) else { return }

        if surfaceTree.zoomed != nil {
            if derivedConfig.splitPreserveZoom.contains(.navigation) {
                surfaceTree = SplitTree(
                    root: surfaceTree.root,
                    zoomed: surfaceTree.root?.node(view: nextSurface))
            } else {
                surfaceTree = SplitTree(root: surfaceTree.root, zoomed: nil)
            }
        }

        if focusedSurface !== nextSurface {
            focusedSurfaceDidChange(to: nextSurface)
        }

        if isPaneShowingVisualAgent(nextSurface.id) {
            // Never assign firstResponder to a backing terminal hidden behind
            // its per-pane Visual Agent view; instead clear responder to the
            // window content view so the destination pane's focus bridge claims
            // keyboard focus cleanly once `isFocusedContainer` flips true.
            if let previousSurface, previousSurface !== nextSurface {
                _ = previousSurface.resignFirstResponder()
                previousSurface.focusDidChange(false)
            }
            if let window, window.isKeyWindow, window.firstResponder !== window.contentView {
                window.makeFirstResponder(window.contentView)
            }
            syncFocusToSurfaceTree()
            return
        }

        // Move focus to the next surface
        DispatchQueue.main.async {
            Ghostty.moveFocus(to: nextSurface, from: previousSurface)
        }
    }

    @objc private func ghosttyDidToggleSplitZoom(_ notification: Notification) {
        // The target must be within our tree
        guard let target = notification.object as? Ghostty.SurfaceView else { return }
        guard let targetNode = surfaceTree.root?.node(view: target) else { return }

        // Toggle the zoomed state
        if surfaceTree.zoomed == targetNode {
            // Already zoomed, unzoom it
            surfaceTree = SplitTree(root: surfaceTree.root, zoomed: nil)
        } else {
            // We require that the split tree have splits
            guard surfaceTree.isSplit else { return }

            // Not zoomed or different node zoomed, zoom this node
            surfaceTree = SplitTree(root: surfaceTree.root, zoomed: targetNode)
        }

        // Move focus to our window. Importantly this ensures that if we click the
        // reset zoom button in a tab bar of an unfocused tab that we become focused.
        window?.makeKeyAndOrderFront(nil)

        // Ensure focus stays on the target surface. We lose focus when we do
        // this so we need to grab it again.
        DispatchQueue.main.async {
            Ghostty.moveFocus(to: target)
        }
    }

    @objc private func ghosttyDidResizeSplit(_ notification: Notification) {
        // The target must be within our tree
        guard let target = notification.object as? Ghostty.SurfaceView else { return }
        guard let targetNode = surfaceTree.root?.node(view: target) else { return }

        // Extract direction and amount from notification
        guard let directionAny = notification.userInfo?[Ghostty.Notification.ResizeSplitDirectionKey] else { return }
        guard let direction = directionAny as? Ghostty.SplitResizeDirection else { return }

        guard let amountAny = notification.userInfo?[Ghostty.Notification.ResizeSplitAmountKey] else { return }
        guard let amount = amountAny as? UInt16 else { return }

        // Convert Ghostty.SplitResizeDirection to SplitTree.Spatial.Direction
        let spatialDirection: SplitTree<Ghostty.SurfaceView>.Spatial.Direction
        switch direction {
        case .up: spatialDirection = .up
        case .down: spatialDirection = .down
        case .left: spatialDirection = .left
        case .right: spatialDirection = .right
        }

        // Use viewBounds for the spatial calculation bounds
        let bounds = CGRect(origin: .zero, size: surfaceTree.viewBounds())

        // Perform the resize using the new SplitTree resize method
        do {
            surfaceTree = try surfaceTree.resizing(node: targetNode, by: amount, in: spatialDirection, with: bounds)
        } catch {
            Ghostty.logger.warning("failed to resize split: \(error, privacy: .public)")
        }
    }

    @objc private func ghosttyDidPresentTerminal(_ notification: Notification) {
        guard let target = notification.object as? Ghostty.SurfaceView else { return }
        guard surfaceTree.contains(target) else { return }

        // Bring the window to front and focus the surface.
        window?.makeKeyAndOrderFront(nil)

        // We use a small delay to ensure this runs after any UI cleanup
        // (e.g., command palette restoring focus to its original surface).
        Ghostty.moveFocus(to: target)
        Ghostty.moveFocus(to: target, delay: 0.1)

        // Show a brief highlight to help the user locate the presented terminal.
        target.highlight()
    }

    @objc private func ghosttySurfaceDragEndedNoTarget(_ notification: Notification) {
        guard let target = notification.object as? Ghostty.SurfaceView else { return }
        guard let targetNode = surfaceTree.root?.node(view: target) else { return }

        // If our tree isn't split, then we never create a new window, because
        // it is already a single split.
        guard surfaceTree.isSplit else { return }

        // If we are removing our focused surface then we move it. We need to
        // keep track of our old one so undo sends focus back to the right place.
        let oldFocusedSurface = focusedSurface
        if focusedSurface == target {
            focusedSurface = findNextFocusTargetAfterClosing(node: targetNode)
        }

        // Remove the surface from our tree
        let removedTree = surfaceTree.removing(targetNode)

        // Create a new tree with the dragged surface and open a new window
        let newTree = SplitTree<Ghostty.SurfaceView>(view: target)

        // Treat our undo below as a full group.
        undoManager?.beginUndoGrouping()
        undoManager?.setActionName("Move Split")
        defer {
            undoManager?.endUndoGrouping()
        }

        replaceSurfaceTree(removedTree, moveFocusFrom: oldFocusedSurface)
        _ = TerminalController.newWindow(
            ghostty,
            tree: newTree,
            position: notification.userInfo?[Notification.Name.ghosttySurfaceDragEndedNoTargetPointKey] as? NSPoint,
            confirmUndo: false,
            inheritBackgroundOpacity: isBackgroundOpaque)
    }

    // MARK: Local Events

    private func localEventHandler(_ event: NSEvent) -> NSEvent? {
        return switch event.type {
        case .flagsChanged:
            localEventFlagsChanged(event)

        default:
            event
        }
    }

    private func localEventFlagsChanged(_ event: NSEvent) -> NSEvent? {
        var surfaces: [Ghostty.SurfaceView] = surfaceTree.map { $0 }

        // If we're the main window receiving key input, then we want to avoid
        // calling this on the actual first responder because that'll trigger a
        // double flagsChanged call. Remembered terminal focus is not sufficient:
        // a sidebar field or command palette may currently own first responder.
        if NSApp.mainWindow == window {
            surfaces = surfaces.filter {
                $0 != focusedSurface || !$0.isFirstResponder
            }
        }

        for surface in surfaces {
            surface.flagsChanged(with: event)
        }

        return event
    }

    // MARK: TerminalViewDelegate

    func focusedSurfaceDidChange(to: Ghostty.SurfaceView?) {
        let lastFocusedSurface = focusedSurface
        focusedSurface = to

        // Important to cancel any prior subscriptions
        focusedSurfaceCancellables = []

        // Setup our title listener. If we have a focused surface we always use that.
        // Otherwise, we try to use our last focused surface. In either case, we only
        // want to care if the surface is in the tree so we don't listen to titles of
        // closed surfaces.
        if let titleSurface = focusedSurface ?? lastFocusedSurface,
           surfaceTree.contains(titleSurface) {
            // If we have a surface, we want to listen for title changes.
            titleSurface.$title
                .combineLatest(titleSurface.$bell)
                .map { [weak self] in self?.computeTitle(title: $0, bell: $1) ?? "" }
                .sink { [weak self] in self?.titleDidChange(to: $0) }
                .store(in: &focusedSurfaceCancellables)
        } else {
            // There is no surface to listen to titles for.
            titleDidChange(to: "👻")
        }
    }

    private func computeTitle(title: String, bell: Bool) -> String {
        var result = title
        if bell && ghostty.config.bellFeatures.contains(.title) {
            result = "🔔 \(result)"
        }

        return result
    }

    private func titleDidChange(to: String) {
        lastComputedTitle = to
        applyTitleToWindow()
    }

    @objc private func agentSessionStateDidChange(_ notification: Notification) {
        guard !isClosingWindow, let terminalWindow = window as? TerminalWindow else { return }
        if let affected = notification.userInfo?[Notification.Name.agentSessionSurfaceIDsKey] as? [String] {
            let matchesWindow = surfaceTree.contains { affected.contains($0.id.uuidString) }
            guard matchesWindow else { return }
        }
        terminalWindow.syncWindowTitleAppearance()
    }

    @objc private func ghosttyCommandDidFinish(_ notification: Notification) {
        guard !isClosingWindow else { return }
        guard let surface = notification.object as? Ghostty.SurfaceView,
              surfaceTree.contains(surface) else { return }
        (window as? TerminalWindow)?.syncWindowTitleAppearance()
    }

    private func applyTitleToWindow() {
        guard let window else { return }

        let persistedTitle: String
        if let titleOverride {
            persistedTitle = titleOverride
            window.title = computeTitle(
                title: titleOverride,
                bell: focusedSurface?.bell ?? false)
        } else if let deferredWindowTitle {
            persistedTitle = deferredWindowTitle
            window.title = deferredWindowTitle
        } else {
            persistedTitle = focusedSurface?.title ?? lastComputedTitle
            window.title = lastComputedTitle
        }

        (window as? TerminalWindow)?.syncWindowTitleAppearance()

        // An unmaterialized tab has no new terminal title to persist. In
        // particular, configuring its nil override must not cache "👻" over
        // the previous session's real title. Explicit renames still persist.
        guard titleOverride != nil || !surfaceTree.isEmpty else { return }
        SessionPersistence.updateTitleMetadata(
            surfaceIDs: titleMetadataSurfaceIDs,
            title: persistedTitle)
    }

    func pwdDidChange(to: URL?) {
        guard let window else { return }
        (window as? TerminalWindow)?.syncWindowTitleAppearance()

        if derivedConfig.macosTitlebarProxyIcon == .visible {
            // Use the 'to' URL directly
            window.representedURL = to
        } else {
            window.representedURL = nil
        }
    }

    func cellSizeDidChange(to: NSSize) {
        guard derivedConfig.windowStepResize else { return }
        // Stage manager can sometimes present windows in such a way that the
        // cell size is temporarily zero due to the window being tiny. We can't
        // set content resize increments to this value, so avoid an assertion failure.
        guard to.width > 0 && to.height > 0 else { return }
        self.window?.contentResizeIncrements = to
    }

    func performSplitAction(_ action: TerminalSplitOperation) {
        switch action {
        case .resize(let resize):
            splitDidResize(node: resize.node, to: resize.ratio)
        case .drop(let drop):
            splitDidDrop(source: drop.payload, destination: drop.destination, zone: drop.zone)
        }
    }

    func openFileTreeDirectory(_ url: URL, action: FileTreeTerminalAction) {
        var config = Ghostty.SurfaceConfiguration()
        let activeSurface = focusedSurface ?? surfaceTree.root?.leftmostLeaf()
        let path = url.path(percentEncoded: false)
        if let activeSurface,
           case .remote = activeSurface.sshConnectionState,
           let fgPID = activeSurface.surfaceModel?.foregroundPID,
           let cloneCmd = Ghostty.Surface.sshCloneCommand(
               processGroupID: fgPID,
               remoteDirectory: path
           ) {
            config.command = cloneCmd
        } else {
            config.workingDirectory = path
        }

        openDirectory(config: config, action: action)
    }

    /// Opens a local directory in a new tab, window, or split, optionally running an initial shell command.
    func openLocalDirectory(
        _ url: URL,
        action: FileTreeTerminalAction,
        initialCommand: String? = nil
    ) {
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = url.path(percentEncoded: false)
        if let initialCommand, !initialCommand.isEmpty {
            config.initialInput = initialCommand.hasSuffix("\n")
                ? initialCommand
                : initialCommand + "\n"
        }

        openDirectory(config: config, action: action)
    }

    private func openDirectory(
        config: Ghostty.SurfaceConfiguration,
        action: FileTreeTerminalAction
    ) {
        switch action {
        case .newTab:
            _ = TerminalController.newTab(
                ghostty,
                from: window,
                withBaseConfig: config
            )
        case .newWindow:
            _ = TerminalController.newWindow(
                ghostty,
                withBaseConfig: config,
                withParent: window
            )
        case .splitRight:
            openFileTreeSplit(direction: .right, config: config)
        case .splitDown:
            openFileTreeSplit(direction: .down, config: config)
        case .splitLeft:
            openFileTreeSplit(direction: .left, config: config)
        case .splitUp:
            openFileTreeSplit(direction: .up, config: config)
        }
    }

    private func openFileTreeSplit(
        direction: SplitTree<Ghostty.SurfaceView>.NewDirection,
        config: Ghostty.SurfaceConfiguration
    ) {
        embeddedToolDeck?.selectTerminal()
        guard let target = focusedSurface ?? surfaceTree.root?.leftmostLeaf() else { return }
        _ = newSplit(at: target, direction: direction, baseConfig: config)
    }

    private func splitDidResize(node: SplitTree<Ghostty.SurfaceView>.Node, to newRatio: Double) {
        let resizedNode = node.resizing(to: newRatio)
        do {
            surfaceTree = try surfaceTree.replacing(node: node, with: resizedNode)
        } catch {
            Ghostty.logger.warning("failed to replace node during split resize: \(error, privacy: .public)")
        }
    }

    private func splitDidDrop(
        source: Ghostty.SurfaceView,
        destination: Ghostty.SurfaceView,
        zone: TerminalSplitDropZone
    ) {
        // Map drop zone to split direction
        let direction: SplitTree<Ghostty.SurfaceView>.NewDirection = switch zone {
        case .top: .up
        case .bottom: .down
        case .left: .left
        case .right: .right
        }

        // Check if source is in our tree
        if let sourceNode = surfaceTree.root?.node(view: source) {
            // Source is in our tree - same window move
            let treeWithoutSource = surfaceTree.removing(sourceNode)
            let newTree: SplitTree<Ghostty.SurfaceView>
            do {
                newTree = try treeWithoutSource.inserting(view: source, at: destination, direction: direction)
            } catch {
                Ghostty.logger.warning("failed to insert surface during drop: \(error, privacy: .public)")
                return
            }

            replaceSurfaceTree(
                newTree,
                moveFocusTo: source,
                moveFocusFrom: focusedSurface,
                undoAction: "Move Split")
            return
        }

        // Source is not in our tree - search other windows
        var sourceController: BaseTerminalController?
        var sourceNode: SplitTree<Ghostty.SurfaceView>.Node?
        for window in NSApp.windows {
            guard let controller = window.windowController as? BaseTerminalController else { continue }
            guard controller !== self else { continue }
            if let node = controller.surfaceTree.root?.node(view: source) {
                sourceController = controller
                sourceNode = node
                break
            }
        }

        guard let sourceController, let sourceNode else {
            Ghostty.logger.warning("source surface not found in any window during drop")
            return
        }

        // Remove from source controller's tree and add it to our tree.
        // We do this first because if there is an error then we can
        // abort.
        let newTree: SplitTree<Ghostty.SurfaceView>
        do {
            newTree = try surfaceTree.inserting(view: source, at: destination, direction: direction)
        } catch {
            Ghostty.logger.warning("failed to insert surface during cross-window drop: \(error, privacy: .public)")
            return
        }

        // Treat our undo below as a full group.
        undoManager?.beginUndoGrouping()
        undoManager?.setActionName("Move Split")
        defer {
            undoManager?.endUndoGrouping()
        }

        // Remove the node from the source.
        sourceController.removeSurfaceNode(sourceNode)

        // Add in the surface to our tree
        replaceSurfaceTree(
            newTree,
            moveFocusTo: source,
            moveFocusFrom: focusedSurface)
    }

    func performAction(_ action: String, on surfaceView: Ghostty.SurfaceView) {
        guard let surface = surfaceView.surface else { return }
        let len = action.utf8CString.count
        if len == 0 { return }
        _ = action.withCString { cString in
            ghostty_surface_binding_action(surface, cString, UInt(len - 1))
        }
    }

    // MARK: Appearance

    /// Toggle the background opacity between transparent and opaque states.
    /// Do nothing if the configured background-opacity is >= 1 (already opaque).
    /// Subclasses should override this to add platform-specific checks and sync appearance.
    func toggleBackgroundOpacity() {
        // Do nothing if config is already fully opaque
        guard ghostty.config.backgroundOpacity < 1 else { return }

        // Do nothing if in fullscreen (transparency doesn't apply in fullscreen)
        guard let window, !window.styleMask.contains(.fullScreen) else { return }

        let newValue = !isBackgroundOpaque
        let controllers = NSApplication.shared.windows.compactMap {
            $0.windowController as? BaseTerminalController
        }

        for controller in controllers {
            controller.isBackgroundOpaque = newValue
            controller.syncAppearance()
        }
    }

    /// Override this to resync any appearance related properties. This will be called automatically
    /// when certain window properties change that affect appearance. The list below should be updated
    /// as we add new things:
    ///
    ///  - ``toggleBackgroundOpacity``
    func syncAppearance() {
        // Purposely a no-op. This lets subclasses override this and we can call
        // it virtually from here.
    }

    // MARK: Fullscreen

    /// Toggle fullscreen for the given mode.
    func toggleFullscreen(mode: FullscreenMode) {
        // We need a window to fullscreen
        guard let window = self.window else { return }

        // If we have a previous fullscreen style initialized, we want to check if
        // our mode changed. If it changed and we're in fullscreen, we exit so we can
        // toggle it next time. If it changed and we're not in fullscreen we can just
        // switch the handler.
        var newStyle = mode.style(for: window)
        newStyle?.delegate = self
        old: if let oldStyle = self.fullscreenStyle {
            // If we're not fullscreen, we can nil it out so we get the new style
            if !oldStyle.isFullscreen {
                self.fullscreenStyle = newStyle
                break old
            }

            assert(oldStyle.isFullscreen)

            // We consider our mode changed if the types change (obvious) but
            // also if its nil (not obvious) because nil means that the style has
            // likely changed but we don't support it.
            if newStyle == nil || type(of: newStyle!) != type(of: oldStyle) {
                // Our mode changed. Exit fullscreen (since we're toggling anyways)
                // and then set the new style for future use
                oldStyle.exit()
                self.fullscreenStyle = newStyle

                // We're done
                return
            }

            // Style is the same.
        } else {
            // We have no previous style
            self.fullscreenStyle = newStyle
        }
        guard let fullscreenStyle else { return }

        if fullscreenStyle.isFullscreen {
            fullscreenStyle.exit()
        } else {
            fullscreenStyle.enter()
        }
    }

    func fullscreenDidChange() {
        guard let fullscreenStyle else { return }

        // When we enter fullscreen, we want to show the update overlay so that it
        // is easily visible. For native fullscreen this is visible by showing the
        // menubar but we don't want to rely on that.
        if fullscreenStyle.isFullscreen {
            updateOverlayIsVisible = true
        } else {
            updateOverlayIsVisible = defaultUpdateOverlayVisibility()
        }

        // Reparent titlebar controls and dismiss transient panels across fullscreen transitions.
        (window as? TerminalWindow)?.handleFullscreenContainerChange()

        // Always resync our appearance
        syncAppearance()
    }

    // MARK: NSWindowController

    override func windowDidLoad() {
        super.windowDidLoad()

        // Setup our undo manager.

        // Everything beyond here is setting up the window
        guard let window else { return }

        // We always initialize our fullscreen style to native if we can because
        // initialization sets up some state (i.e. observers). If its set already
        // somehow we don't do this.
        if fullscreenStyle == nil {
            fullscreenStyle = NativeFullscreen(window)
            fullscreenStyle?.delegate = self
        }

        // Set our update overlay state
        updateOverlayIsVisible = defaultUpdateOverlayVisibility()
    }

    func defaultUpdateOverlayVisibility() -> Bool {
        guard let window else { return true }

        // No titlebar we always show the update overlay because it can't support
        // updates in the titlebar
        guard window.styleMask.contains(.titled) else {
            return true
        }

        // If it's a non terminal window we can't trust it has an update accessory,
        // so we always want to show the overlay.
        guard let window = window as? TerminalWindow else {
            return true
        }

        // Show the overlay if the window isn't.
        return !window.supportsUpdateAccessory
    }

    // MARK: NSWindowDelegate

    /// Check whether window should be closed without showing an alert
    func windowCanBeClosedWithoutConfirmation() -> Bool {
        // We must have a window. Is it even possible not to?
        guard window != nil else { return true }

        // If we have no surfaces, close.
        if surfaceTree.isEmpty { return true }

        // If we already have an alert, continue with it
        guard alert == nil else { return false }

        // If our surfaces don't require confirmation, close.
        if !surfaceTree.contains(where: { $0.needsConfirmQuit }) { return true }

        return false
    }

    // This is called when performClose is called on a window (NOT when close()
    // is called directly). performClose is called primarily when UI elements such
    // as the "red X" are pressed.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !windowCanBeClosedWithoutConfirmation() else {
            return true
        }
        // We require confirmation, so show an alert as long as we aren't already.
        confirmClose(
            messageText: String(localized: "Close Terminal?"),
            informativeText: String(localized: "The terminal still has a running process. If you close the terminal the process will be killed.")
        ) { [weak self] in
            self?.window?.close()
        }

        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard let window else { return }

        for surfaceView in surfaceTree {
            cancelPendingClipboardConfirmation(for: surfaceView)
        }

        // Emit a final bell-state transition so any observers can clear state
        // without separately tracking NSWindow lifecycle events.
        if bell {
            bell = false
            NotificationCenter.default.post(
                name: .terminalWindowBellDidChangeNotification,
                object: self,
                userInfo: [Notification.Name.terminalWindowHasBellKey: false]
            )
        }

        prepareForWindowClose()

        // I don't know if this is required anymore. We previously had a ref cycle between
        // the view and the window so we had to nil this out to break it but I think this
        // may now be resolved. We should verify that no memory leaks and we can remove this.
        window.contentView = nil

        // Make sure we clean up all our undos
        window.undoManager?.removeAllActions(withTarget: self)
    }

    /// Resolves the terminal surface that should receive keyboard focus when
    /// this window becomes active or key.
    var targetTerminalSurfaceForFocus: Ghostty.SurfaceView? {
        if let focusedSurface, surfaceTree.contains(focusedSurface) {
            return focusedSurface
        }
        return surfaceTree.first
    }

    private func isProtectedInteractiveResponder(
        _ responder: NSResponder?,
        in window: NSWindow
    ) -> Bool {
        guard let responder else { return false }
        if responder === window { return false }
        if let view = responder as? NSView, view.window !== window {
            return false
        }
        if responder is NSText || responder is Ghostty.InspectorView {
            return true
        }
        if let view = responder as? NSView {
            var current: NSView? = view
            while let candidate = current {
                if candidate is WincEditorNSView
                    || candidate is WincInlineMarkdownNSView
                    || candidate is WincConversationContainerNSView {
                    return true
                }
                current = candidate.superview
            }
        }
        return false
    }

    func markPendingExplicitTabSwitchFocus() {
        guard !isClosingWindow else { return }
        pendingExplicitTabSwitchFocus = true
    }

    func consumePendingExplicitTabSwitchFocus() -> Bool {
        defer { pendingExplicitTabSwitchFocus = false }
        return pendingExplicitTabSwitchFocus
    }

    /// Ensures this tab's visible center terminal receives keyboard focus after
    /// an explicit tab switch — both synchronously and on the next runloop turn
    /// once AppKit tab-group selection and shared chrome reparenting settle.
    ///
    /// Restores `window.firstResponder` whenever this window is selected in its
    /// tab group (even if `isKeyWindow` flips on a later turn), while only
    /// clearing `pendingExplicitTabSwitchFocus` once `isKeyWindow` is true and
    /// at least one surface is materialized so deferred/hibernated tabs still
    /// transfer focus when `restoreFocusedSurface(_:)` completes.
    func focusTerminalForTabSwitch(in targetWindow: NSWindow? = nil) {
        guard !isClosingWindow, let window = targetWindow ?? self.window else { return }
        if window.isKeyWindow || window.tabGroup == nil || window.tabGroup?.selectedWindow === window {
            restoreTerminalFirstResponderIfAppropriate(
                for: window,
                preserveProtectedResponder: false
            )
        }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, !self.isClosingWindow else { return }
            guard window.isKeyWindow || window.tabGroup == nil || window.tabGroup?.selectedWindow === window else {
                return
            }
            if window.isKeyWindow && !self.surfaceTree.isEmpty {
                self.pendingExplicitTabSwitchFocus = false
            }
            self.restoreTerminalFirstResponderIfAppropriate(
                for: window,
                preserveProtectedResponder: false
            )
        }
    }

    /// Restores `firstResponder` to this tab's active terminal surface when the
    /// terminal is visible and uncovered. Passive callers (`Cmd+Tab` /
    /// `windowDidBecomeKey`) preserve active text editor / Winc / Inspector
    /// focus, while an explicit tab switch passes
    /// `preserveProtectedResponder: false` so keyboard focus moves immediately
    /// to the destination terminal and reconciles `surface.focused` even if it
    /// was already `firstResponder` with a stale `focused == false` edge.
    func restoreTerminalFirstResponderIfAppropriate(
        for targetWindow: NSWindow? = nil,
        preserveProtectedResponder: Bool = true
    ) {
        guard !isClosingWindow,
              let window = targetWindow ?? self.window,
              let targetSurface = targetTerminalSurfaceForFocus else {
            return
        }
        // Never steal focus onto a backing terminal surface that is currently
        // covered by its own split-pane Visual Agent view.
        if isPaneShowingVisualAgent(targetSurface.id) {
            syncFocusToSurfaceTree()
            return
        }

        let currentResponder = window.firstResponder
        let responderIsLiveSurfaceInTree: Bool = {
            guard let surface = currentResponder as? Ghostty.SurfaceView else { return false }
            return surface.window === window
                && surfaceTree.contains(surface)
                && !surface.isHiddenOrHasHiddenAncestor
        }()
        if responderIsLiveSurfaceInTree && !preserveProtectedResponder && !isTerminalCoveredByToolTab {
            if let liveSurface = currentResponder as? Ghostty.SurfaceView,
               focusedSurface !== liveSurface {
                focusedSurfaceDidChange(to: liveSurface)
            }
            syncFocusToSurfaceTree()
            return
        }
        let shouldRestore = TerminalFocusRestorationPolicy.shouldRestoreTerminalFirstResponder(
            isCoveredByOverlay: isTerminalCoveredByToolTab,
            isFocusedToolDeckShowingToolTab: embeddedToolDeck?.isFocusedGroupShowingToolTab == true,
            commandPaletteIsShowing: isOverlayPaletteShowing,
            hasAgentSessionDrawer: agentSessionDrawer != nil,
            hasAttachedSheet: window.attachedSheet != nil,
            hasActiveTerminalSearch: targetSurface.searchState != nil,
            responderIsLiveSurfaceInTree: responderIsLiveSurfaceInTree,
            responderIsProtectedInteractiveInput: isProtectedInteractiveResponder(currentResponder, in: window),
            preserveProtectedResponder: preserveProtectedResponder
        )
        guard shouldRestore else { return }

        if focusedSurface !== targetSurface {
            focusedSurfaceDidChange(to: targetSurface)
        }

        if targetSurface.window === window {
            window.makeFirstResponder(targetSurface)
            syncFocusToSurfaceTree()
        } else {
            Ghostty.moveFocus(to: targetSurface)
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // Memory pressure or background-tab reclamation can suspend an inactive
        // tab's GPU targets. Becoming key must restore visibility and schedule
        // an immediate frame even before WindowServer updates occlusionState.
        syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)

        // Distinguish explicit tab switches (move focus straight onto the
        // visible center terminal) from passive app reactivation like Cmd+Tab
        // (preserve active text/Winc/Inspector focus). If this tab is still
        // materializing deferred/hibernated surfaces (`surfaceTree.isEmpty`),
        // retain the flag so `restoreFocusedSurface(_:)` consumes it once the
        // surface mounts.
        let preserveProtected: Bool
        if surfaceTree.isEmpty {
            preserveProtected = !pendingExplicitTabSwitchFocus
        } else {
            preserveProtected = !consumePendingExplicitTabSwitchFocus()
        }

        // Ensure the active terminal surface owns first responder when the
        // window becomes key. Doing this synchronously avoids a 2-tick lag and
        // prevents AppKit from leaving focus on window/chrome containers.
        restoreTerminalFirstResponderIfAppropriate(
            preserveProtectedResponder: preserveProtected
        )
        syncFocusToSurfaceTree()

        // Becoming key can race with responder updates and NSWindowTabGroup
        // selection/occlusion updates when activating a tab. Re-sync on the
        // next runloop so both visibility and split focus have settled.
        DispatchQueue.main.async {
            self.syncSurfaceTreeOcclusionState()
            if let window = self.window,
               window.isKeyWindow,
               window.tabGroup == nil || window.tabGroup?.selectedWindow === window {
                self.restoreTerminalFirstResponderIfAppropriate(
                    for: window,
                    preserveProtectedResponder: preserveProtected
                )
            }
            self.syncFocusToSurfaceTree()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        // Becoming/losing key means we have to notify our surface(s) that we have focus
        // so things like cursors blink, pty events are sent, etc.
        self.syncFocusToSurfaceTree()
        syncSurfaceTreeOcclusionState()
    }

    func windowDidBecomeMain(_ notification: Notification) {
        syncSurfaceTreeOcclusionState()
    }

    func windowDidResignMain(_ notification: Notification) {
        syncSurfaceTreeOcclusionState()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        syncSurfaceTreeOcclusionState()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        syncSurfaceTreeOcclusionState()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        syncSurfaceTreeOcclusionState()
    }

    /// True when this window is the active tab in its native tab group (or not tabbed).
    var isSelectedInTabGroup: Bool {
        guard let window else { return false }
        if let tabGroup = window.tabGroup {
            return tabGroup.selectedWindow === window
        }
        return true
    }

    /// True when an in-window auxiliary tool tab currently covers the terminal surface.
    var isTerminalCoveredByToolTab: Bool { false }

    /// In-window top tool tab deck, overridden by `TerminalController`.
    var embeddedToolDeck: EmbeddedToolTabDeck? { nil }

    /// Pure visibility policy for a terminal window's surfaces.
    ///
    /// During macOS `NSWindowTabGroup` tab swaps (`makeKeyAndOrderFront`),
    /// AppKit often delivers `windowDidBecomeKey` / `windowDidBecomeMain`
    /// before WindowServer asynchronously sets `occlusionState.contains(.visible)`
    /// (and sometimes never emits a follow-up `didChangeOcclusionState` because
    /// the shared tab-group frame was already visible). Treating a selected,
    /// uncovered, non-miniaturized tab as visible when it is key or when its
    /// tab group is currently visible prevents the terminal canvas from staying
    /// blank until an app switch forces another occlusion pass.
    /// Pure visibility policy for the window's active content surface (including
    /// in-window Bot, Visual Agent, and embedded Winc tool overlays that cover
    /// the underlying terminal canvas).
    static func shouldRenderWindowContent(
        isSelectedInTabGroup: Bool,
        isMiniaturized: Bool,
        windowIsKey: Bool,
        windowOcclusionVisible: Bool,
        anyTabInGroupOcclusionVisible: Bool
    ) -> Bool {
        guard isSelectedInTabGroup, !isMiniaturized else {
            return false
        }
        return windowOcclusionVisible || windowIsKey || anyTabInGroupOcclusionVisible
    }

    static func shouldRenderSurfaces(
        isSelectedInTabGroup: Bool,
        isCoveredByOverlay: Bool,
        isMiniaturized: Bool,
        windowIsKey: Bool,
        windowOcclusionVisible: Bool,
        anyTabInGroupOcclusionVisible: Bool
    ) -> Bool {
        guard !isCoveredByOverlay else {
            return false
        }
        return shouldRenderWindowContent(
            isSelectedInTabGroup: isSelectedInTabGroup,
            isMiniaturized: isMiniaturized,
            windowIsKey: windowIsKey,
            windowOcclusionVisible: windowOcclusionVisible,
            anyTabInGroupOcclusionVisible: anyTabInGroupOcclusionVisible
        )
    }

    func syncSurfaceTreeOcclusionState(forceRefreshIfVisible: Bool = false) {
        let windowOcclusionVisible = self.window?.occlusionState.contains(.visible) ?? false
        let anyTabInGroupOcclusionVisible = self.window?.tabGroup?.windows.contains(where: {
            $0.occlusionState.contains(.visible)
        }) ?? false
        let windowContentVisible = Self.shouldRenderWindowContent(
            isSelectedInTabGroup: isSelectedInTabGroup,
            isMiniaturized: self.window?.isMiniaturized ?? false,
            windowIsKey: self.window?.isKeyWindow ?? false,
            windowOcclusionVisible: windowOcclusionVisible,
            anyTabInGroupOcclusionVisible: anyTabInGroupOcclusionVisible
        )
        let visible = Self.shouldRenderSurfaces(
            isSelectedInTabGroup: isSelectedInTabGroup,
            isCoveredByOverlay: isTerminalCoveredByToolTab,
            isMiniaturized: self.window?.isMiniaturized ?? false,
            windowIsKey: self.window?.isKeyWindow ?? false,
            windowOcclusionVisible: windowOcclusionVisible,
            anyTabInGroupOcclusionVisible: anyTabInGroupOcclusionVisible
        )
        let wasReleased = hasReleasedIdleRenderTargets
        if windowContentVisible {
            lastVisibleAt = Date()
            hasReleasedIdleRenderTargets = false
        }
        for view in surfaceTree {
            guard let surface = view.surface else { continue }
            let leafVisible = Self.shouldRenderLeafSurface(
                treeVisible: visible,
                isPaneCoveredByVisualAgent: isPaneShowingVisualAgent(view.id)
            )
            if view.isWindowVisible != leafVisible {
                ghostty_surface_set_occlusion(surface, leafVisible)
                view.isWindowVisible = leafVisible
                if leafVisible {
                    view.ensureVisibleLayerAndRedraw()
                }
            } else if leafVisible && (wasReleased || forceRefreshIfVisible || view.hasPurgedOrMissingBackingSurface) {
                ghostty_surface_set_occlusion(surface, true)
                view.ensureVisibleLayerAndRedraw()
            }
        }
        if windowContentVisible && (wasReleased || forceRefreshIfVisible) {
            restoreVisibleWincRenderBuffers()
        }
    }

    @discardableResult
    private func reclaimOccludedWincRenderBuffers() -> Int {
        guard let root = window?.contentView else { return 0 }
        return Self.reclaimWincRenderBuffers(in: root)
    }

    private func restoreVisibleWincRenderBuffers() {
        guard let root = window?.contentView else { return }
        Self.restoreWincRenderBuffers(in: root)
    }

    static func reclaimWincRenderBuffers(in root: NSView) -> Int {
        var reclaimed = 0
        var stack: [NSView] = [root]
        while let current = stack.popLast() {
            if let wincView = current as? any WincReclaimableRenderView {
                if wincView.reclaimOffscreenRenderBuffers() {
                    reclaimed += 1
                }
            }
            if !current.subviews.isEmpty {
                stack.append(contentsOf: current.subviews)
            }
        }
        return reclaimed
    }

    static func restoreWincRenderBuffers(in root: NSView) {
        var stack: [NSView] = [root]
        while let current = stack.popLast() {
            if let wincView = current as? any WincReclaimableRenderView {
                wincView.restoreRenderBuffersIfNeeded()
            }
            if !current.subviews.isEmpty {
                stack.append(contentsOf: current.subviews)
            }
        }
    }

    @objc private func inactiveTerminalRenderingSettingDidChange(_ notification: Notification) {
        guard notification.object as? Bool == false else { return }
        syncSurfaceTreeOcclusionState()
    }

    /// Release GPU swap-chain buffers for a background tab that has remained
    /// hidden for at least `idleSeconds`, preserving its last presented layer
    /// snapshot (`clear_last_target: false`) so switching back never flashes black.
    func releaseIdleBackgroundRenderTargets(
        idleSeconds: TimeInterval,
        now: Date = Date()
    ) -> Int {
        guard let window,
              !window.isKeyWindow,
              !window.isMainWindow,
              !hasReleasedIdleRenderTargets else {
            return 0
        }
        let isCurrentlyVisible = isSelectedInTabGroup
            && window.occlusionState.contains(.visible)
            && !window.isMiniaturized
        guard !isCurrentlyVisible else {
            lastVisibleAt = now
            return 0
        }
        guard now.timeIntervalSince(lastVisibleAt) >= idleSeconds else { return 0 }

        var released = 0
        for view in surfaceTree {
            guard let surface = view.surface else { continue }
            ghostty_surface_set_occlusion(surface, false)
            view.isWindowVisible = false
            ghostty_surface_release_render_targets(surface, false)
            // Keep the last presented IOSurface intact for 0ms tab switching
            // when RAM is plentiful, while allowing the kernel to reclaim its
            // physical pages automatically under memory pressure.
            view.markBackingSurfacePurgeableVolatile()
            released += 1
        }
        released += reclaimOccludedWincRenderBuffers()
        if released > 0 {
            hasReleasedIdleRenderTargets = true
        }
        return released
    }

    /// Release GPU render targets for windows that are genuinely occluded, or for
    /// non-key windows when the user explicitly enables background-only rendering.
    func releaseInactiveRenderTargets() -> Int {
        guard let window, !window.isKeyWindow else { return 0 }
        let backgroundOnlyWhenInactive = UserDefaults.standard.bool(
            forKey: TerminalRenderingSettings.backgroundOnlyWhenInactiveKey
        )
        let isOccludedOrBackgroundTab = !isSelectedInTabGroup
            || !window.occlusionState.contains(.visible)
            || window.isMiniaturized
        guard backgroundOnlyWhenInactive || isOccludedOrBackgroundTab else { return 0 }

        var released = 0
        for view in surfaceTree {
            guard let surface = view.surface else { continue }
            ghostty_surface_set_occlusion(surface, false)
            view.isWindowVisible = false
            ghostty_surface_release_render_targets(surface, false)
            if isOccludedOrBackgroundTab {
                view.markBackingSurfacePurgeableVolatile()
            }
            released += 1
        }
        if isOccludedOrBackgroundTab {
            released += reclaimOccludedWincRenderBuffers()
        }
        if released > 0 {
            hasReleasedIdleRenderTargets = true
        }
        return released
    }

    func windowDidResize(_ notification: Notification) {
        windowFrameDidChange()
    }

    func windowDidMove(_ notification: Notification) {
        windowFrameDidChange()
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        guard let appDelegate = NSApplication.shared.delegate as? AppDelegate else { return nil }
        return appDelegate.undoManager
    }

    // MARK: First Responder

    @IBAction func close(_ sender: Any) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.requestClose(surface: surface)
    }

    @IBAction func closeWindow(_ sender: Any) {
        guard let window = window else { return }
        window.performClose(sender)
    }

    @IBAction func changeTabTitle(_ sender: Any) {
        if let targetWindow = window {
            let inlineHostWindow =
                targetWindow.tabbedWindows?
                    .first(where: { $0.tabBarView != nil }) as? TerminalWindow
                ?? (targetWindow as? TerminalWindow)

            if let inlineHostWindow, inlineHostWindow.beginInlineTabTitleEdit(for: targetWindow) {
                return
            }
        }

        promptTabTitle()
    }

    @IBAction func splitRight(_ sender: Any) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.split(surface: surface, direction: GHOSTTY_SPLIT_DIRECTION_RIGHT)
    }

    @IBAction func splitLeft(_ sender: Any) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.split(surface: surface, direction: GHOSTTY_SPLIT_DIRECTION_LEFT)
    }

    @IBAction func splitDown(_ sender: Any) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.split(surface: surface, direction: GHOSTTY_SPLIT_DIRECTION_DOWN)
    }

    @IBAction func splitUp(_ sender: Any) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.split(surface: surface, direction: GHOSTTY_SPLIT_DIRECTION_UP)
    }

    @IBAction func splitZoom(_ sender: Any) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.splitToggleZoom(surface: surface)
    }

    @IBAction func splitMoveFocusPrevious(_ sender: Any) {
        splitMoveFocus(direction: .previous)
    }

    @IBAction func splitMoveFocusNext(_ sender: Any) {
        splitMoveFocus(direction: .next)
    }

    @IBAction func splitMoveFocusAbove(_ sender: Any) {
        splitMoveFocus(direction: .up)
    }

    @IBAction func splitMoveFocusBelow(_ sender: Any) {
        splitMoveFocus(direction: .down)
    }

    @IBAction func splitMoveFocusLeft(_ sender: Any) {
        splitMoveFocus(direction: .left)
    }

    @IBAction func splitMoveFocusRight(_ sender: Any) {
        splitMoveFocus(direction: .right)
    }

    @IBAction func equalizeSplits(_ sender: Any) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.splitEqualize(surface: surface)
    }

    @IBAction func moveSplitDividerUp(_ sender: Any) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.splitResize(surface: surface, direction: .up, amount: 10)
    }

    @IBAction func moveSplitDividerDown(_ sender: Any) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.splitResize(surface: surface, direction: .down, amount: 10)
    }

    @IBAction func moveSplitDividerLeft(_ sender: Any) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.splitResize(surface: surface, direction: .left, amount: 10)
    }

    @IBAction func moveSplitDividerRight(_ sender: Any) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.splitResize(surface: surface, direction: .right, amount: 10)
    }

    private func splitMoveFocus(direction: Ghostty.SplitFocusDirection) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.splitMoveFocus(surface: surface, direction: direction)
    }

    @IBAction func increaseFontSize(_ sender: Any) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.changeFontSize(surface: surface, .increase(1))
    }

    @IBAction func decreaseFontSize(_ sender: Any) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.changeFontSize(surface: surface, .decrease(1))
    }

    @IBAction func resetFontSize(_ sender: Any) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.changeFontSize(surface: surface, .reset)
    }

    @IBAction func toggleCommandPalette(_ sender: Any?) {
        commandPaletteIsShowing.toggle()
        if commandPaletteIsShowing {
            FloatingBubbleCoordinator.shared.noteFeatureUsed(FloatingBubbleID.commandPaletteSearch)
            focusedSurface?.dismissBotMentionPicker(restoreFocus: false)
            // Fix the incorrect focus when toggling from InlineTitleEditor
            // When toggling the command palette from the inline title editor,
            // the first responder state of the surface is changed quickly from true to false.

            // `makeFirstResponder:` is called by the title editor when finishing,
            // but it happens **after** the command palette is shown,
            // so the `focused` is set to `true` while the command palette is shown.
            // (Could be an AppKit issue as well, since the resign is not called after but the command palette is receiving `keyDown`).

            // Since `performKeyEquivalent(with:)` is called on all of the subviews
            // until one of the return `true` so the paste action is consumed by the surface
            // instead of the first responder (command palette).
            _ = focusedSurface?.resignFirstResponder()
        }
    }

    @IBAction func toggleBotMentionPicker(_ sender: Any?) {
        focusedSurface?.toggleBotMentionPicker()
    }

    @IBAction func find(_ sender: Any) {
        focusedSurface?.find(sender)
    }

    @IBAction func selectionForFind(_ sender: Any) {
        focusedSurface?.selectionForFind(sender)
    }

    @IBAction func scrollToSelection(_ sender: Any) {
        focusedSurface?.scrollToSelection(sender)
    }

    @IBAction func findNext(_ sender: Any) {
        focusedSurface?.findNext(sender)
    }

    @IBAction func findPrevious(_ sender: Any) {
        focusedSurface?.findPrevious(sender)
    }

    @IBAction func findHide(_ sender: Any) {
        focusedSurface?.findHide(sender)
    }

    @objc func resetTerminal(_ sender: Any) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.resetTerminal(surface: surface)
    }

    private struct DerivedConfig {
        let macosTitlebarProxyIcon: Ghostty.MacOSTitlebarProxyIcon
        let windowStepResize: Bool
        let focusFollowsMouse: Bool
        let splitPreserveZoom: Ghostty.Config.SplitPreserveZoom

        init() {
            self.macosTitlebarProxyIcon = .visible
            self.windowStepResize = false
            self.focusFollowsMouse = false
            self.splitPreserveZoom = .init()
        }

        init(_ config: Ghostty.Config) {
            self.macosTitlebarProxyIcon = config.macosTitlebarProxyIcon
            self.windowStepResize = config.windowStepResize
            self.focusFollowsMouse = config.focusFollowsMouse
            self.splitPreserveZoom = config.splitPreserveZoom
        }
    }
}

extension BaseTerminalController: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(findHide):
            return focusedSurface?.searchState != nil

        default:
            return true
        }
    }

    // MARK: - Surface Color Scheme

    /// Update the surface tree's color scheme only when it actually changes.
    ///
    /// Calling ``ghostty_surface_set_color_scheme`` triggers
    /// ``syncAppearance(_:)`` via notification,
    /// so we avoid redundant calls.
    func updateColorSchemeForSurfaceTree() {
        /// Derive the target scheme from `window-theme` or system appearance.
        /// We set the scheme on surfaces so they pick the correct theme
        /// and let ``syncAppearance(_:)`` update the window accordingly.
        ///
        /// Using App's effectiveAppearance here to prevent incorrect updates.
        let themeAppearance = NSApplication.shared.effectiveAppearance
        let scheme: ghostty_color_scheme_e
        if themeAppearance.isDark {
            scheme = GHOSTTY_COLOR_SCHEME_DARK
        } else {
            scheme = GHOSTTY_COLOR_SCHEME_LIGHT
        }
        guard scheme != appliedColorScheme else {
            return
        }
        for surfaceView in surfaceTree {
            if let surface = surfaceView.surface {
                ghostty_surface_set_color_scheme(surface, scheme)
            }
        }
        appliedColorScheme = scheme
    }
}

// MARK: Clipboard Confirmation

extension BaseTerminalController {
    /// Presents clipboard confirmations published by surfaces in this controller.
    private func setupClipboardConfirmationPublisher() {
        clipboardConfirmationCancellable = $surfaceTree
            // Rebuild the merged publisher whenever the split tree changes.
            .map { tree in
                Publishers.MergeMany(tree.map { surface in
                    // Carry the stable value-type ID rather than capturing the
                    // surface in the operator chain. The subscription therefore
                    // cannot extend the SurfaceView's lifetime.
                    let id = surface.id
                    return surface.$pendingClipboardConfirmation
                        .map { (id, $0) }
                        .eraseToAnyPublisher()
                })
                .eraseToAnyPublisher()
            }
            // Cancelling the old MergeMany releases every subscription for
            // surfaces removed from the current tree.
            .switchToLatest()
            // Published emits synchronously from the libghostty callback. Hop
            // to the main queue both for AppKit and so completing a request
            // cannot invalidate callback state while that callback is active.
            .receive(on: DispatchQueue.main)
            // The cancellable is controller-owned, so capture it weakly here to
            // avoid controller -> cancellable -> sink -> controller.
            .sink { [weak self] id, request in
                guard let self,
                      let surface = surfaceTree.first(where: { $0.id == id }) else { return }
                onConfirmClipboardRequest(request, for: surface)
            }
    }

    private func onConfirmClipboardRequest(
        _ request: Ghostty.ClipboardConfirmationRequest?,
        for target: Ghostty.SurfaceView
    ) {
        guard let request else {
            guard target.pendingClipboardConfirmation == nil,
                  let confirmation = clipboardConfirmation,
                  confirmation.confirmation.surface === target else { return }
            dismissClipboardConfirmation(confirmation)
            return
        }

        // Ignore values queued before a newer request replaced them.
        guard target.pendingClipboardConfirmation === request else { return }

        // SurfaceView.didSet has already cancelled the request that this one
        // replaced. If that request owns the visible sheet, update the sheet
        // in place. Dismissing it would briefly return focus to the terminal,
        // which can produce another request and repeat the cycle. Requests
        // from other surfaces cannot replace a window-modal sheet.
        if let confirmation = clipboardConfirmation {
            if confirmation.confirmation === request { return }
            guard confirmation.confirmation.surface === target else {
                target.pendingClipboardConfirmation = nil
                return
            }
            confirmation.replaceConfirmation(with: request)
            return
        }

        // A clipboard confirmation can originate from a surface that isn't
        // focused. Presenting its sheet immediately would bring that surface's
        // window or tab forward and steal focus. Signal that it needs attention,
        // retain the request on the surface, and present it only after the
        // surface gains focus.
        if !target.focused {
            if !target.bell {
                NotificationCenter.default.post(
                    name: .ghosttyBellDidRing,
                    object: target)
            }
            return
        }

        // Preserve the prior behavior for confirmation types other than an
        // OSC 52 read: only the controller's selected surface may present it.
        guard target == focusedSurface else {
            target.pendingClipboardConfirmation = nil
            return
        }
        _ = presentClipboardConfirmation(request)
    }

    private func presentClipboardConfirmation(
        _ request: Ghostty.ClipboardConfirmationRequest
    ) -> Bool {
        guard clipboardConfirmation == nil, let window else { return false }

        clipboardConfirmation = ClipboardConfirmationController(
            confirmation: request,
            delegate: self
        )
        window.beginSheet(clipboardConfirmation!.window!)
        return true
    }

    private func dismissClipboardConfirmation(
        _ confirmation: ClipboardConfirmationController
    ) {
        guard clipboardConfirmation === confirmation else { return }
        clipboardConfirmation = nil
        if let confirmationWindow = confirmation.window {
            window?.endSheet(confirmationWindow)
        }
    }

    private func presentPendingClipboardConfirmation(for target: Ghostty.SurfaceView) {
        guard target.focused,
              target == focusedSurface,
              let request = target.pendingClipboardConfirmation else { return }
        onConfirmClipboardRequest(request, for: target)
    }

    private func cancelPendingClipboardConfirmation(for target: Ghostty.SurfaceView) {
        if let confirmation = clipboardConfirmation,
           confirmation.confirmation.surface === target {
            dismissClipboardConfirmation(confirmation)
        }
        target.pendingClipboardConfirmation = nil
    }

    func clipboardConfirmationComplete(_ action: ClipboardConfirmationView.Action, remember: Bool) {
        // End our clipboard confirmation no matter what
        guard let cc = self.clipboardConfirmation else { return }
        dismissClipboardConfirmation(cc)

        switch action {
        case .cancel:
            cc.confirmation.cancel()
        case .confirm:
            cc.confirmation.complete(remember: remember)
        }

        // Clear only if this is still the surface's current request. Completing
        // the request may synchronously cause a newer request to replace it.
        if let target = cc.confirmation.surface,
           target.pendingClipboardConfirmation === cc.confirmation {
            target.pendingClipboardConfirmation = nil
        }
    }
}

// MARK: Combine Methods

extension BaseTerminalController {
    /// Publishes an app-wide notification whenever this terminal window's aggregate
    /// bell state changes.
    private func setupBellNotificationPublisher() {
        bellStateCancellable = surfaceValuesPublisher(valueKeyPath: \.bell, publisherKeyPath: \.$bell)
            .map { $0.values.contains(true) }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hasBell in
                guard let self else { return }
                bell = hasBell
                NotificationCenter.default.post(
                    name: .terminalWindowBellDidChangeNotification,
                    object: self,
                    userInfo: [Notification.Name.terminalWindowHasBellKey: hasBell]
                )
            }
    }

    /// Creates a publisher for values on all surfaces in this controller's tree.
    ///
    /// The publisher emits a dictionary of surface IDs to values whenever the tree changes
    /// or any surface publishes a new value for the key path.
    func surfaceValuesPublisher<Value>(
        valueKeyPath: KeyPath<Ghostty.SurfaceView, Value>,
        publisherKeyPath: KeyPath<Ghostty.SurfaceView, Published<Value>.Publisher>
    ) -> AnyPublisher<[Ghostty.SurfaceView.ID: Value], Never> {
        // `surfaceTree` can be replaced entirely when splits are added/removed/closed.
        // For each tree snapshot we build a fresh publisher that watches all surfaces
        // in that snapshot.
        $surfaceTree
            .map { tree in
                tree.valuesPublisher(
                    valueKeyPath: valueKeyPath,
                    publisherKeyPath: publisherKeyPath
                )
            }
            // Keep only the latest tree publisher active. This automatically cancels
            // subscriptions for old/removed surfaces when the tree changes.
            .switchToLatest()
            .eraseToAnyPublisher()
    }
}

// MARK: Notifications

extension Notification.Name {
    /// Terminal window aggregate bell state changed.
    static let terminalWindowBellDidChangeNotification = Notification.Name("dev.adeck.mac.terminalWindowBellDidChange")
    static let terminalWindowHasBellKey = terminalWindowBellDidChangeNotification.rawValue + ".hasBell"
}
