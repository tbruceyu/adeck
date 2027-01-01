import AppKit
import AdeckHUD
import CoreServices
import SwiftUI
import GhosttyKit
import UniformTypeIdentifiers
import os

private enum TerminalChromeStyle {
    static var accent: Color { AdeckHighlight.accent }
    static var accentBright: Color { AdeckHighlight.foreground }
    static let raised = Color.primary.opacity(0.055)
    static let hairline = Color.primary.opacity(0.09)
}

enum FileTreeTerminalAction {
    case newTab
    case newWindow
    case splitRight
    case splitDown
    case splitLeft
    case splitUp
}

/// This delegate is notified of actions and property changes regarding the terminal view. This
/// delegate is optional and can be used by a TerminalView caller to react to changes such as
/// titles being set, cell sizes being changed, etc.
protocol TerminalViewDelegate: AnyObject {
    /// Called when the currently focused surface changed. This can be nil.
    func focusedSurfaceDidChange(to: Ghostty.SurfaceView?)

    /// The URL of the pwd should change.
    func pwdDidChange(to: URL?)

    /// The cell size changed.
    func cellSizeDidChange(to: NSSize)

    /// Perform an action. At the time of writing this is only triggered by the command palette.
    func performAction(_ action: String, on: Ghostty.SurfaceView)

    /// A split tree operation
    func performSplitAction(_ action: TerminalSplitOperation)

    /// Open a terminal rooted at a directory selected in the file tree.
    func openFileTreeDirectory(_ url: URL, action: FileTreeTerminalAction)

    /// The selected tab's restoration placeholder has entered the view hierarchy.
    func restorationPlaceholderDidAppear()
    func restorationPlaceholderDidDisappear()
}

/// The view model is a required implementation for TerminalView callers. This contains
/// the main state between the TerminalView caller and SwiftUI. This abstraction is what
/// allows AppKit to own most of the data in SwiftUI.
protocol TerminalViewModel: ObservableObject {
    /// The tree of terminal surfaces (splits) within the view. This is mutated by TerminalView
    /// and children. This should be @Published.
    var surfaceTree: SplitTree<Ghostty.SurfaceView> { get set }

    /// The selected tab is waiting for saved terminal surfaces to finish loading.
    var terminalIsRestoring: Bool { get }

    /// The command palette state.
    var commandPaletteIsShowing: Bool { get set }

    /// Whether the right sidebar should be visible.
    var rightSidebarIsExpanded: Bool { get set }
    var rightSidebarSelectedModule: SidebarModule { get set }

    /// The update overlay should be visible.
    var updateOverlayIsVisible: Bool { get }

    /// Right-edge slide-in drawer presenting an Agent session detail view.
    var agentSessionDrawer: AgentSessionDrawerPresentation? { get set }

    /// Optional per-window deck of in-window top tool tabs (File Preview, Git,
    /// Agent Session, Token Usage) rendered above the terminal canvas.
    var embeddedToolDeck: EmbeddedToolTabDeck? { get }
}

/// The main terminal view. This terminal view supports splits.
struct TerminalView<ViewModel: TerminalViewModel>: View {
    @ObservedObject var ghostty: Ghostty.App

    // The required view model
    @ObservedObject var viewModel: ViewModel

    // An optional delegate to receive information about terminal changes.
    weak var delegate: (any TerminalViewDelegate)?

    // Drives the Chrome-style vertical tab rail. Non-nil once the owning
    // window exists; only rendered when `macos-window-tabs = left`. Defaults to
    // nil so callers that don't use tabs (e.g. the quick terminal) are unaffected.
    var tabsModel: WindowTabsModel?

    // Some embedded terminal surfaces provide their own chrome and should not
    // show the standard right sidebar rail.
    var showsRightSidebar: Bool

    init(
        ghostty: Ghostty.App,
        viewModel: ViewModel,
        delegate: (any TerminalViewDelegate)?,
        tabsModel: WindowTabsModel? = nil,
        showsRightSidebar: Bool = true
    ) {
        self.ghostty = ghostty
        self.viewModel = viewModel
        self.delegate = delegate
        self.tabsModel = tabsModel
        self.showsRightSidebar = showsRightSidebar

        let initialSurface: Ghostty.SurfaceView? = {
            if case .leaf(let view) = viewModel.surfaceTree.root {
                return view
            }
            return nil
        }()
        _lastFocusedSurface = State(initialValue: initialSurface.map(Weak.init))
    }

    /// The most recently focused surface, equal to `focusedSurface` when it is non-nil.
    @State private var lastFocusedSurface: Weak<Ghostty.SurfaceView>?

    /// Ensures `delegate?.focusedSurfaceDidChange(to:)` runs once on appear even
    /// when `lastFocusedSurface` was pre-seeded synchronously in `init`.
    @State private var hasNotifiedInitialFocus = false

    /// Active interactive resize handles (sidebars, split dividers) currently
    /// being dragged in this window. While non-empty, terminal surfaces defer
    /// PTY resize (`TIOCSWINSZ`) and Metal target reallocation until release.
    @State private var activeResizeSources: Set<String> = []

    @ObservedObject private var experimentalFeatures = ExperimentalFeaturesSettings.shared
    @ObservedObject private var adeckDaemonRailStore = AdeckDaemonRailWorkspaceStore.shared

    /// Keeps at most one warm inline AdeckDaemon view alive on the currently selected
    /// tab window so toggling back and forth between a Bot tab and a Terminal tab is
    /// instantaneous and preserves scroll position without tearing down Winc or Metal.
    /// Cleared immediately when another tab becomes selected or the window closes.
    @State private var warmAdeckDaemonConversationID: String?

    private var isInteractiveLayoutResizing: Bool {
        !activeResizeSources.isEmpty
    }

    private func setLayoutResizing(_ active: Bool, source: String) {
        if active {
            activeResizeSources.insert(source)
        } else {
            activeResizeSources.remove(source)
        }
    }

    // This seems like a crutch after switching from SwiftUI to AppKit lifecycle.
    @FocusState private var focused: Bool

    // Various state values sent back up from the currently focused terminals.
    @FocusedValue(\.ghosttySurfaceView) private var focusedSurface
    @FocusedValue(\.ghosttySurfacePwd) private var surfacePwd
    @FocusedValue(\.ghosttySurfaceCellSize) private var cellSize

    // The pwd of the focused surface as a URL. Prefer the AppKit-tracked
    // surface's own pwd — `@FocusedValue(\.ghosttySurfacePwd)` lags behind
    // first-responder-driven split focus the same way `focusedSurface` does.
    private var pwdURL: URL? {
        let rawPwd = lastFocusedSurface?.value?.effectivePwd ?? surfacePwd
        guard let rawPwd, !rawPwd.isEmpty else { return nil }
        return URL(fileURLWithPath: rawPwd)
    }

    /// Surface the right sidebar is bound to. Prefer `lastFocusedSurface`,
    /// which is kept current by both `@FocusedValue` clicks *and* the AppKit
    /// `ghosttySurfaceDidBecomeFocused` signal. Preferring `@FocusedValue`
    /// directly is wrong: after a click on pane B, keyboard/split navigation
    /// back to pane A updates `lastFocusedSurface` but leaves `focusedSurface`
    /// stuck on B — so the sidebar kept showing the sibling split's process /
    /// agent session while the user was looking at the agent pane.
    ///
    /// Do **not** fall back to `leftmostLeaf()` here: after Cmd+D the new pane
    /// is focused but often isn't leftmost, and a nil/stale
    /// `lastFocusedSurface` would keep showing the original pane's Traecli on
    /// the empty split.
    private var sidebarSurface: Ghostty.SurfaceView? {
        lastFocusedSurface?.value ?? focusedSurface
    }

    private var sidebarRootURL: URL? {
        // Bind directory to the same surface as the sidebar, not the possibly
        // stale `@FocusedValue` pwd from a sibling split or a child script's cwd.
        if let resolved = WorkspaceTargetResolver.localDirectoryURL(for: sidebarSurface) {
            return resolved
        }
        guard let rawPwd = surfacePwd, !rawPwd.isEmpty else { return nil }
        return URL(fileURLWithPath: rawPwd)
    }

    var body: some View {
        switch ghostty.readiness {
        case .loading:
            Text("Loading")
        case .error:
            ErrorView()
        case .ready:
            GeometryReader { geo in
                let showsLeftSidebar = ghostty.config.macosWindowTabs == .left && tabsModel != nil
                HStack(spacing: 0) {
                    if ghostty.config.macosWindowTabs == .left, let tabsModel {
                        VerticalTabRail(
                            model: tabsModel,
                            ghostty: ghostty,
                            topInset: ghostty.config.macosTitlebarStyle == .hidden ? 28 : 0,
                            containerWidth: geo.size.width,
                            onResizeStateChange: { setLayoutResizing($0, source: "leftSidebar") })
                    }

                    readyContent(
                        windowWidth: geo.size.width,
                        showsLeftSidebar: showsLeftSidebar)
                }
                .coordinateSpace(name: VerticalTabRail.resizeSpace)
                .coordinateSpace(name: RightVerticalSidebar.resizeSpace)
                .coordinateSpace(name: AgentSessionDetailDrawerPanel.resizeSpace)
                .environment(\.ghosttyIsInteractiveResizing, isInteractiveLayoutResizing)
                .environment(\.ghosttyLayoutResizeStateChange) { active, source in
                    setLayoutResizing(active, source: source)
                }
            }
        }
    }

    @ViewBuilder
    private func readyContent(
        windowWidth: CGFloat,
        showsLeftSidebar: Bool
    ) -> some View {
        let owningWindow = tabsModel?.anchorWindow ?? lastFocusedSurface?.value?.window
        let isSelectedInTabGroup: Bool = {
            guard let owningWindow else { return true }
            if let tabsModel,
               let matchingTab = tabsModel.tabs.first(where: { $0.window === owningWindow }) {
                return matchingTab.isSelected
            }
            if let selected = owningWindow.tabGroup?.selectedWindow {
                return selected === owningWindow
            }
            return true
        }()
        let adeckDaemonFeatureActive = showsLeftSidebar && experimentalFeatures.adeckDaemonEnabled
        let presentedAdeckDaemonID: String? = (adeckDaemonFeatureActive && isSelectedInTabGroup)
            ? adeckDaemonRailStore.presentedConversationID(for: owningWindow)
            : nil
        let isShowingAdeckDaemon = presentedAdeckDaemonID != nil
        let hostedAdeckDaemonID: String? = isShowingAdeckDaemon
            ? presentedAdeckDaemonID
            : (adeckDaemonFeatureActive && isSelectedInTabGroup ? warmAdeckDaemonConversationID : nil)

        ZStack {
            HStack(spacing: 0) {
                ZStack {
                    if let toolDeck = viewModel.embeddedToolDeck {
                        EmbeddedToolTabSplitWorkspaceView(
                            deck: toolDeck,
                            terminalTitle: terminalTabContextTitle,
                            terminalDirectory: sidebarRootURL,
                            splitCount: viewModel.surfaceTree.root?.leaves().count ?? 1,
                            hiddenTitlebarTopInset: ghostty.config.macosTitlebarStyle == .hidden ? 28 : 0,
                            dividerColor: ghostty.config.splitDividerColor,
                            themeBackgroundColor: lastFocusedSurface?.value?.backgroundColor
                                ?? ghostty.config.backgroundColor,
                            themeForegroundColor: ghostty.config.foregroundColor
                        ) {
                            terminalCanvasColumn
                        }
                    } else {
                        terminalCanvasColumn
                            // Ignore safe area to extend up in to the titlebar region if we have the "hidden" titlebar style
                            .ignoresSafeArea(.container, edges: ghostty.config.macosTitlebarStyle == .hidden ? .top : [])
                    }

                    if let surfaceView = lastFocusedSurface?.value {
                        TerminalCommandPaletteView(
                            surfaceView: surfaceView,
                            isPresented: $viewModel.commandPaletteIsShowing,
                            ghosttyConfig: ghostty.config,
                            updateViewModel: (NSApp.delegate as? AppDelegate)?.updateViewModel) { action in
                            self.delegate?.performAction(action, on: surfaceView)
                        }
                    }

                    // Show update information above all else.
                    if viewModel.updateOverlayIsVisible {
                        UpdateOverlay()
                    }
                }
                .frame(maxWidth: .greatestFiniteMagnitude, maxHeight: .greatestFiniteMagnitude)

                if showsRightSidebar {
                    RightVerticalSidebar(
                        selectedModule: $viewModel.rightSidebarSelectedModule,
                        isExpanded: viewModel.rightSidebarIsExpanded,
                        surfaceID: sidebarSurface?.id,
                        rootURL: sidebarRootURL,
                        surface: sidebarSurface,
                        resolveFocusedSurface: {
                            // AppKit first responder in this window's split tree is
                            // the ground truth for the current History pane.
                            if let fr = viewModel.surfaceTree.first(where: { $0.isFirstResponder }) {
                                return fr
                            }
                            return lastFocusedSurface?.value ?? focusedSurface
                        },
                        containerWidth: windowWidth,
                        showsLeftSidebar: showsLeftSidebar,
                        openDirectoryInTerminal: { url, action in
                            delegate?.openFileTreeDirectory(url, action: action)
                        },
                        onResizeStateChange: { setLayoutResizing($0, source: "rightSidebar") }
                    )
                }
            }
            .animation(.easeInOut(duration: 0.16), value: viewModel.rightSidebarIsExpanded)
            .frame(maxWidth: .greatestFiniteMagnitude, maxHeight: .greatestFiniteMagnitude)
            .overlay(alignment: .trailing) {
                // Non-modal right-edge slide-in drawer: mounted as an overlay so it
                // never participates in the terminal HStack's sizeThatFits pass and
                // leaves the terminal on the left fully interactive.
                if let drawer = viewModel.agentSessionDrawer {
                    AgentSessionDetailDrawerPanel(
                        presentation: drawer,
                        containerWidth: windowWidth,
                        showsLeftSidebar: showsLeftSidebar,
                        onDismiss: {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                viewModel.agentSessionDrawer = nil
                            }
                            if let surface = lastFocusedSurface?.value ?? focusedSurface,
                               let window = surface.window,
                               window.firstResponder !== surface {
                                window.makeFirstResponder(surface)
                            }
                        }
                    )
                    .transition(.move(edge: .trailing))
                }
            }
            .clipped()
            .animation(.spring(response: 0.24, dampingFraction: 0.92), value: viewModel.agentSessionDrawer != nil)
            .opacity(isShowingAdeckDaemon ? 0 : 1)
            .allowsHitTesting(!isShowingAdeckDaemon)
            .accessibilityHidden(isShowingAdeckDaemon)

            if let hostedAdeckDaemonID {
                AdeckDaemonInlineSessionView(
                    conversationID: hostedAdeckDaemonID,
                    isVisible: isShowingAdeckDaemon,
                    ghostty: ghostty,
                    anchorWindow: owningWindow,
                    hiddenTitlebarTopInset: ghostty.config.macosTitlebarStyle == .hidden ? 28 : 0,
                    dividerColor: ghostty.config.splitDividerColor
                )
                .frame(maxWidth: .greatestFiniteMagnitude, maxHeight: .greatestFiniteMagnitude)
                .opacity(isShowingAdeckDaemon ? 1 : 0)
                .allowsHitTesting(isShowingAdeckDaemon)
                .accessibilityHidden(!isShowingAdeckDaemon)
            }
        }
        .frame(maxWidth: .greatestFiniteMagnitude, maxHeight: .greatestFiniteMagnitude)
        .onChange(of: presentedAdeckDaemonID) { _, nextID in
            if let nextID, isSelectedInTabGroup {
                warmAdeckDaemonConversationID = nextID
            } else if nextID == nil, isSelectedInTabGroup,
                      let surface = lastFocusedSurface?.value ?? focusedSurface,
                      let window = surface.window,
                      window.isKeyWindow,
                      window.firstResponder !== surface {
                window.makeFirstResponder(surface)
            }
        }
        .onChange(of: isSelectedInTabGroup) { _, selected in
            if !selected {
                warmAdeckDaemonConversationID = nil
            } else if let activeID = presentedAdeckDaemonID {
                warmAdeckDaemonConversationID = activeID
            }
        }
        .onChange(of: experimentalFeatures.adeckDaemonEnabled) { _, enabled in
            if !enabled {
                warmAdeckDaemonConversationID = nil
            }
        }
        .onDisappear {
            warmAdeckDaemonConversationID = nil
        }
    }

    private var terminalTabContextTitle: String {
        if let folder = sidebarRootURL?.lastPathComponent,
           !folder.isEmpty,
           folder != "/" {
            return folder
        }
        let surfaceTitle = sidebarSurface?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !surfaceTitle.isEmpty {
            return surfaceTitle
        }
        return String(localized: "Terminal")
    }

    @ViewBuilder
    private var terminalCanvasColumn: some View {
        VStack(spacing: 0) {
            // If we're running in debug mode we show a warning so that users
            // know that performance will be degraded.
            if Ghostty.info.mode == GHOSTTY_BUILD_MODE_DEBUG || Ghostty.info.mode == GHOSTTY_BUILD_MODE_RELEASE_SAFE {
                DebugBuildWarningView()
            }

            ZStack {
                Color.clear
                TerminalSplitTreeView(
                    tree: viewModel.surfaceTree,
                    action: { delegate?.performSplitAction($0) })
                .environmentObject(ghostty)
                .ghosttyLastFocusedSurface(lastFocusedSurface)
                .focused($focused)
                .onAppear {
                    self.focused = true
                    // Seed focus if the initial surface's becomeFirstResponder
                    // ran before this subscriber existed — otherwise the Info
                    // sidebar stays unbound until the user splits/clicks.
                    // Prefer the live FocusedValue / single-leaf tree only;
                    // never grab leftmostLeaf of a multi-pane tree (that
                    // re-binds Info to the wrong split after Cmd+D).
                    if lastFocusedSurface?.value == nil {
                        let seed: Ghostty.SurfaceView? = {
                            if let focusedSurface { return focusedSurface }
                            guard case .leaf(let view) = viewModel.surfaceTree.root else {
                                return nil
                            }
                            return view
                        }()
                        if let seed {
                            lastFocusedSurface = .init(seed)
                            hasNotifiedInitialFocus = true
                            self.delegate?.focusedSurfaceDidChange(to: seed)
                        }
                    } else if !hasNotifiedInitialFocus, let seeded = lastFocusedSurface?.value {
                        hasNotifiedInitialFocus = true
                        self.delegate?.focusedSurfaceDidChange(to: seeded)
                    }
                }
                .onChange(of: focusedSurface) { newValue in
                    // We want to keep track of our last focused surface so even if
                    // we lose focus we keep this set to the last non-nil value.
                    if newValue != nil {
                        lastFocusedSurface = .init(newValue)
                        self.delegate?.focusedSurfaceDidChange(to: newValue)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .ghosttySurfaceDidBecomeFocused)) { note in
                    // `focusedSurface` (`@FocusedValue`) only updates reliably
                    // on a physical mouse click. AppKit first-responder focus
                    // moves — split creation, keyboard split navigation,
                    // focus-follows-mouse — leave it nil *or stale on the
                    // previously clicked pane*. `sidebarSurface` reads
                    // `lastFocusedSurface` only, so this notification is what
                    // keeps the right sidebar (directory / process / agent
                    // session) on the pane that actually has focus. The tree
                    // guard ignores focus events for other windows' panes.
                    guard let surfaceView = note.object as? Ghostty.SurfaceView,
                          viewModel.surfaceTree.contains(surfaceView),
                          surfaceView !== lastFocusedSurface?.value else { return }
                    lastFocusedSurface = .init(surfaceView)
                    self.delegate?.focusedSurfaceDidChange(to: surfaceView)
                }
                .onChange(of: sidebarRootURL) { newValue in
                    self.delegate?.pwdDidChange(to: newValue)
                }
                .onChange(of: cellSize) { newValue in
                    guard let size = newValue else { return }
                    self.delegate?.cellSizeDidChange(to: size)
                }
                .frame(idealWidth: lastFocusedSurface?.value?.initialSize?.width,
                       idealHeight: lastFocusedSurface?.value?.initialSize?.height)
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

struct AgentSessionDetailDrawerPanel: View {
    static let resizeSpace = "agentSessionDrawerResize"
    private static let minWidth: Double = 440
    private static let maxWidth: Double = 860

    let presentation: AgentSessionDrawerPresentation
    let containerWidth: CGFloat
    var showsLeftSidebar: Bool = false
    /// When provided by `TerminalWorkspaceHostView`, AppKit drives drawer
    /// width and drag-resizing directly so the SwiftUI drag handle is bypassed.
    var externalWidth: CGFloat?
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("agentSessionDrawerWidth") private var savedWidth: Double = 680
    @State private var liveWidth: Double?
    @State private var isResizing = false
    @State private var isHoveringHandle = false

    private var availableWidth: Double {
        let leading = showsLeftSidebar
            ? VerticalTabRailLayout.currentOccupiedWidth(isExpanded: LeftSidebarVisibility.shared.isExpanded)
            : 0
        return max(0, Double(containerWidth) - leading)
    }

    private var clampedWidth: CGFloat {
        if let externalWidth {
            return externalWidth
        }
        // Leave room on the left so the terminal stays directly clickable in non-modal mode.
        let maxAllowed = max(360, availableWidth - 120)
        let upper = min(Self.maxWidth, maxAllowed)
        let lower = min(Self.minWidth, upper)
        return CGFloat(min(max(liveWidth ?? savedWidth, lower), upper))
    }

    var body: some View {
        HStack(spacing: 0) {
            if externalWidth == nil {
                // Left-edge drag handle to adjust drawer width within non-fullscreen bounds.
                Color.clear
                    .frame(width: 6)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        guard hovering != isHoveringHandle else { return }
                        isHoveringHandle = hovering
                        if hovering {
                            NSCursor.resizeLeftRight.push()
                        } else {
                            NSCursor.pop()
                        }
                    }
                    .onDisappear {
                        if isHoveringHandle {
                            isHoveringHandle = false
                            NSCursor.pop()
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.resizeSpace))
                            .onChanged { value in
                                isResizing = true
                                let maxAllowed = max(360, availableWidth - 120)
                                let upper = min(Self.maxWidth, maxAllowed)
                                let lower = min(Self.minWidth, upper)
                                let proposed = Double(containerWidth - value.location.x)
                                liveWidth = min(max(proposed, lower), upper)
                            }
                            .onEnded { _ in
                                isResizing = false
                                if let committed = liveWidth {
                                    savedWidth = committed
                                    liveWidth = nil
                                }
                            }
                    )
                    .overlay(alignment: .trailing) {
                        Rectangle()
                            .fill(isResizing ? AdeckHighlight.accent.opacity(0.65) : Color.primary.opacity(0.12))
                            .frame(width: isResizing ? 2 : 1)
                    }
            }

            AgentSessionDetailView(
                record: presentation.record,
                workingDirectory: presentation.workingDirectory,
                initialSearchQuery: presentation.initialSearchQuery,
                initialSearchOptions: presentation.initialSearchOptions,
                initialScrollToTurnID: presentation.initialScrollToTurnID,
                initialScrollToTurnToken: presentation.initialScrollToTurnToken,
                onClose: onDismiss
            )
            .id(presentation.id)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: clampedWidth)
        .frame(maxHeight: .infinity)
        .overlay(alignment: .leading) {
            // Crisp two-layer leading seam (outer dark boundary + subtle inner specular rim)
            // plus multi-stop ambient & contact drop shadows so the drawer separates cleanly
            // from the same-theme terminal surface without expensive dynamic `.shadow()` paths.
            let isDark = (colorScheme == .dark)
            ZStack(alignment: .trailing) {
                LinearGradient(
                    stops: isDark ? [
                        .init(color: Color.clear, location: 0.0),
                        .init(color: Color.black.opacity(0.06), location: 0.35),
                        .init(color: Color.black.opacity(0.18), location: 0.68),
                        .init(color: Color.black.opacity(0.40), location: 0.90),
                        .init(color: Color.black.opacity(0.56), location: 1.0),
                    ] : [
                        .init(color: Color.clear, location: 0.0),
                        .init(color: Color.black.opacity(0.03), location: 0.40),
                        .init(color: Color.black.opacity(0.09), location: 0.72),
                        .init(color: Color.black.opacity(0.18), location: 0.92),
                        .init(color: Color.black.opacity(0.26), location: 1.0),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: 48)

                LinearGradient(
                    colors: [Color.clear, Color.black.opacity(isDark ? 0.50 : 0.22)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: 8)
            }
            .frame(width: 48)
            .offset(x: -48)
            .allowsHitTesting(false)
        }
        .overlay(alignment: .leading) {
            let isDark = (colorScheme == .dark)
            HStack(spacing: 0) {
                Rectangle()
                    .fill(Color.black.opacity(isDark ? 0.58 : 0.18))
                    .frame(width: 1)
                Rectangle()
                    .fill(Color.white.opacity(isDark ? 0.13 : 0.72))
                    .frame(width: 1)
            }
            .allowsHitTesting(false)
        }
    }
}

struct TerminalRestorationPlaceholder: View {
    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.small)
            Text("Restoring terminal…")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("terminal-restoration-placeholder")
    }
}

private struct SidebarModuleFramesKey: PreferenceKey {
    static let defaultValue: [SidebarModule: CGRect] = [:]

    static func reduce(value: inout [SidebarModule: CGRect], nextValue: () -> [SidebarModule: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct SidebarModuleTabBar: View {
    @Binding var selectedModule: SidebarModule
    var mode: RightSidebarPresentationMode = .terminal
    @ObservedObject private var order = RightSidebarOrder.shared
    @State private var frames: [SidebarModule: CGRect] = [:]
    @State private var dragFrames: [SidebarModule: CGRect] = [:]
    @State private var draggingModule: SidebarModule?
    @State private var workingOrder: [SidebarModule] = []
    @State private var translation: CGFloat = 0
    @GestureState private var isDragging = false

    private static let coordinateSpace = "rightSidebarModuleTabs"
    private static let spacing: CGFloat = 4

    private var visibleModules: [SidebarModule] {
        order.modules(for: mode)
    }

    var body: some View {
        let modules = visibleModules
        GeometryReader { geometry in
            ScrollView(.horizontal) {
                HStack(spacing: Self.spacing) {
                    ForEach(modules) { module in
                        moduleButton(module)
                            .background {
                                GeometryReader { itemGeometry in
                                    Color.clear.preference(
                                        key: SidebarModuleFramesKey.self,
                                        value: [module: itemGeometry.frame(in: .named(Self.coordinateSpace))])
                                }
                            }
                            .offset(x: offset(for: module, in: modules))
                            .zIndex(draggingModule == module ? 1 : 0)
                            .animation(
                                draggingModule == module ? nil : .easeInOut(duration: 0.15),
                                value: workingOrder)
                            .highPriorityGesture(reorderGesture(
                                for: module,
                                in: modules,
                                bounds: CGRect(origin: .zero, size: geometry.size)
                            ))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .scrollIndicators(.hidden)
            .coordinateSpace(name: Self.coordinateSpace)
        }
        .frame(height: 42)
        .background(Color.primary.opacity(0.025))
        .onPreferenceChange(SidebarModuleFramesKey.self) { frames = $0 }
        .onChange(of: isDragging) { active in
            if !active { resetDrag() }
        }
        .onChange(of: selectedModule) { _ in resetDrag() }
        .onChange(of: order.modules) { _ in resetDrag() }
        .onChange(of: mode) { _ in resetDrag() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            resetDrag()
        }
        .onDisappear { resetDrag() }
    }

    private func moduleButton(_ module: SidebarModule) -> some View {
        let isSelected = selectedModule == module
        return Button {
            guard draggingModule == nil else { return }
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                selectedModule = module
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: module.systemImage)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .symbolRenderingMode(.hierarchical)
                if isSelected {
                    Text(module.title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
            }
            .foregroundStyle(isSelected ? TerminalChromeStyle.accentBright : Color.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? TerminalChromeStyle.accent.opacity(0.14) : Color.clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(isSelected ? TerminalChromeStyle.accent.opacity(0.24) : Color.clear, lineWidth: 1)
                    )
            )
            .contentShape(Rectangle())
            .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.plain)
        .help(module.title)
        .accessibilityLabel(module.title)
        .accessibilityHint("Drag to reorder")
        .accessibilityIdentifier("right-sidebar-tab-\(module.rawValue)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func reorderGesture(
        for module: SidebarModule,
        in modules: [SidebarModule],
        bounds: CGRect
    ) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.coordinateSpace))
            .updating($isDragging) { _, active, _ in active = true }
            .onChanged { value in
                if draggingModule == nil {
                    guard modules.allSatisfy({ frames[$0] != nil }) else { return }
                    draggingModule = module
                    dragFrames = frames
                    workingOrder = modules
                }
                guard draggingModule == module else { return }
                translation = value.translation.width
                workingOrder = SidebarModule.reordered(
                    modules,
                    dragging: module,
                    translation: translation,
                    frames: dragFrames,
                    axis: .horizontal
                )
            }
            .onEnded { value in
                let commitBounds = bounds.insetBy(dx: -64, dy: -64)
                if draggingModule == module, commitBounds.contains(value.location) {
                    let reordered = SidebarModule.reordered(
                        modules,
                        dragging: module,
                        translation: value.translation.width,
                        frames: dragFrames,
                        axis: .horizontal
                    )
                    order.updateVisible(reordered, for: mode)
                }
                resetDrag()
            }
    }

    private func offset(for module: SidebarModule, in modules: [SidebarModule]) -> CGFloat {
        guard let draggingModule, let frame = dragFrames[module], let first = modules.first else { return 0 }
        if module == draggingModule { return translation }
        var x = dragFrames[first]?.minX ?? 10
        for item in workingOrder {
            if item == module { return x - frame.minX }
            x += (dragFrames[item]?.width ?? 0) + Self.spacing
        }
        return 0
    }

    private func resetDrag() {
        draggingModule = nil
        dragFrames = [:]
        workingOrder = []
        translation = 0
    }
}

private struct SidebarModuleCompactStrip: View {
    let selectedModule: SidebarModule
    var mode: RightSidebarPresentationMode = .terminal
    let onSelect: (SidebarModule) -> Void

    @ObservedObject private var order = RightSidebarOrder.shared
    @State private var frames: [SidebarModule: CGRect] = [:]
    @State private var dragFrames: [SidebarModule: CGRect] = [:]
    @State private var draggingModule: SidebarModule?
    @State private var workingOrder: [SidebarModule] = []
    @State private var translation: CGFloat = 0
    @GestureState private var isDragging = false

    private static let coordinateSpace = "rightSidebarCompactModuleTabs"
    private static let spacing: CGFloat = 6

    private var visibleModules: [SidebarModule] {
        order.modules(for: mode)
    }

    var body: some View {
        let modules = visibleModules
        GeometryReader { geometry in
            VStack(spacing: Self.spacing) {
                ForEach(modules) { module in
                    Button {
                        guard draggingModule == nil else { return }
                        onSelect(module)
                    } label: {
                        Image(systemName: module.systemImage)
                            .font(.system(size: 13, weight: selectedModule == module ? .semibold : .regular))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(
                                selectedModule == module ? TerminalChromeStyle.accentBright : Color.secondary
                            )
                            .frame(width: 32, height: 32)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(
                                        selectedModule == module
                                            ? TerminalChromeStyle.accent.opacity(0.16)
                                            : Color.clear
                                    )
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(module.title)
                    .accessibilityLabel(module.title)
                    .accessibilityHint("Drag to reorder")
                    .accessibilityAddTraits(selectedModule == module ? .isSelected : [])
                    .background {
                        GeometryReader { itemGeometry in
                            Color.clear.preference(
                                key: SidebarModuleFramesKey.self,
                                value: [module: itemGeometry.frame(in: .named(Self.coordinateSpace))])
                        }
                    }
                    .offset(y: offset(for: module, in: modules))
                    .zIndex(draggingModule == module ? 1 : 0)
                    .animation(
                        draggingModule == module ? nil : .easeInOut(duration: 0.15),
                        value: workingOrder
                    )
                    .highPriorityGesture(reorderGesture(
                        for: module,
                        in: modules,
                        bounds: CGRect(origin: .zero, size: geometry.size)
                    ))
                }

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .coordinateSpace(name: Self.coordinateSpace)
        }
        .onPreferenceChange(SidebarModuleFramesKey.self) { frames = $0 }
        .onChange(of: isDragging) { active in
            if !active { resetDrag() }
        }
        .onChange(of: order.modules) { _ in resetDrag() }
        .onChange(of: mode) { _ in resetDrag() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            resetDrag()
        }
        .onDisappear { resetDrag() }
    }

    private func reorderGesture(
        for module: SidebarModule,
        in modules: [SidebarModule],
        bounds: CGRect
    ) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.coordinateSpace))
            .updating($isDragging) { _, active, _ in active = true }
            .onChanged { value in
                if draggingModule == nil {
                    guard modules.allSatisfy({ frames[$0] != nil }) else { return }
                    draggingModule = module
                    dragFrames = frames
                    workingOrder = modules
                }
                guard draggingModule == module else { return }
                translation = value.translation.height
                workingOrder = SidebarModule.reordered(
                    modules,
                    dragging: module,
                    translation: translation,
                    frames: dragFrames,
                    axis: .vertical
                )
            }
            .onEnded { value in
                let commitBounds = bounds.insetBy(dx: -64, dy: -64)
                if draggingModule == module, commitBounds.contains(value.location) {
                    let reordered = SidebarModule.reordered(
                        modules,
                        dragging: module,
                        translation: value.translation.height,
                        frames: dragFrames,
                        axis: .vertical
                    )
                    order.updateVisible(reordered, for: mode)
                }
                resetDrag()
            }
    }

    private func offset(for module: SidebarModule, in modules: [SidebarModule]) -> CGFloat {
        guard let draggingModule, let frame = dragFrames[module], let first = modules.first else { return 0 }
        if module == draggingModule { return translation }
        var y = dragFrames[first]?.minY ?? 8
        for item in workingOrder {
            if item == module { return y - frame.minY }
            y += (dragFrames[item]?.height ?? 0) + Self.spacing
        }
        return 0
    }

    private func resetDrag() {
        draggingModule = nil
        dragFrames = [:]
        workingOrder = []
        translation = 0
    }
}

enum RightSidebarLayout {
    static let widthDefaultsKey = "rightSidebarWidth"
    static let defaultWidth: Double = 280
    static let compactWidth: CGFloat = 48
    static let minExpandedWidth: Double = 200
    static let maxExpandedWidth: Double = 640
    static let minimumRemainingWidth: Double = 120

    static func contentWidth(isExpanded: Bool, preferredWidth: Double) -> CGFloat {
        guard isExpanded else { return compactWidth }
        return CGFloat(min(max(preferredWidth, minExpandedWidth), maxExpandedWidth))
    }

    static func dragWidth(
        pointerX: CGFloat,
        containerWidth: CGFloat,
        leadingOccupiedWidth: CGFloat = 0,
        handleHalfWidth: CGFloat = SidebarResizeHandle.totalWidth / 2
    ) -> Double {
        let available = max(0, Double(containerWidth - leadingOccupiedWidth))
        let upper = containerWidth > 0
            ? min(maxExpandedWidth, available - minimumRemainingWidth)
            : maxExpandedWidth
        let proposed = Double(containerWidth - pointerX - handleHalfWidth)
        return min(max(proposed, minExpandedWidth), max(minExpandedWidth, upper))
    }
}

/// Thin width/resize shell around `RightVerticalSidebarContent` so dragging
/// the right sidebar updates only a local `@State` width (persisting once on
/// drag end) and never re-evaluates sidebar panels or wakes background tabs.
private struct RightVerticalSidebar: View {
    @Binding var selectedModule: SidebarModule
    let isExpanded: Bool
    let surfaceID: UUID?
    let rootURL: URL?
    let surface: Ghostty.SurfaceView?
    /// Live first-responder surface in this window so command history follows
    /// the pane the user is actually typing in.
    let resolveFocusedSurface: () -> Ghostty.SurfaceView?
    /// Full window width shared with the outer `resizeSpace`, used to turn the
    /// drag's absolute pointer position into a sidebar width.
    let containerWidth: CGFloat
    var showsLeftSidebar: Bool = false
    let openDirectoryInTerminal: (URL, FileTreeTerminalAction) -> Void
    var onResizeStateChange: ((Bool) -> Void)?

    /// Named coordinate space anchored on the outer window container so the
    /// resize handle can read an absolute pointer X regardless of drag history
    /// without needing a nested `GeometryReader` that invalidates on left-rail drags.
    static let resizeSpace = "rightSidebarResize"

    /// Persisted sidebar width, written once when a resize drag completes.
    @AppStorage(RightSidebarLayout.widthDefaultsKey)
    private var persistedWidth: Double = RightSidebarLayout.defaultWidth

    /// Local live width used exclusively while dragging the resize handle.
    @State private var liveWidth: Double?

    var body: some View {
        HStack(spacing: 0) {
            if isExpanded {
                SidebarResizeHandle(
                    coordinateSpaceName: Self.resizeSpace,
                    accentColor: TerminalChromeStyle.accent,
                    hairlineColor: TerminalChromeStyle.hairline,
                    onDragStateChange: handleResizeStateChange
                ) { location in
                    // Sidebar's right edge is pinned to the container's right edge,
                    // so its width is simply the gap from the pointer to that edge.
                    let leadingOccupied: CGFloat = showsLeftSidebar
                        ? CGFloat(VerticalTabRailLayout.currentOccupiedWidth(
                            isExpanded: LeftSidebarVisibility.shared.isExpanded))
                        : 0
                    liveWidth = RightSidebarLayout.dragWidth(
                        pointerX: location.x,
                        containerWidth: containerWidth,
                        leadingOccupiedWidth: leadingOccupied)
                }
            } else {
                Rectangle()
                    .fill(TerminalChromeStyle.hairline)
                    .frame(width: 1)
            }

            RightVerticalSidebarContent(
                selectedModule: $selectedModule,
                isExpanded: isExpanded,
                surfaceID: surfaceID,
                rootURL: rootURL,
                surface: surface,
                resolveFocusedSurface: resolveFocusedSurface,
                openDirectoryInTerminal: openDirectoryInTerminal
            )
            .equatable()
            .frame(width: isExpanded ? clampedWidth : RightSidebarLayout.compactWidth)
        }
        .background(.ultraThinMaterial, ignoresSafeAreaEdges: [])
        .background(
            LinearGradient(
                colors: [
                    TerminalChromeStyle.accent.opacity(0.035),
                    Color.clear,
                    Color.black.opacity(0.025),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            ignoresSafeAreaEdges: []
        )
        .onChange(of: isExpanded) { _, expanded in
            if !expanded, liveWidth != nil {
                handleResizeStateChange(false)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Right sidebar")
    }

    private var clampedWidth: CGFloat {
        RightSidebarLayout.contentWidth(
            isExpanded: true,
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

/// Holds the active shared project sidebar models inside a `@StateObject` so
/// `RightVerticalSidebarContent` resolves File Tree and Changes lazily for the
/// active module instead of eagerly instantiating both on every tab switch.
@MainActor
final class RightSidebarProjectModels: ObservableObject {
    @Published var fileTree: FileTreeSidebarModel
    @Published var changes: ChangesSidebarModel

    private var syncedFileTreeTarget: WorkspaceTarget?
    private var syncedChangesTarget: WorkspaceTarget?
    private var hasSyncedFileTree = false
    private var hasSyncedChanges = false

    init(
        initialTarget: WorkspaceTarget?,
        initialModule: SidebarModule,
        isExpanded: Bool
    ) {
        if isExpanded && initialModule == .fileTree {
            self.fileTree = ProjectSidebarRegistry.shared.fileTreeModel(for: initialTarget)
            self.changes = ProjectSidebarRegistry.shared.changesModel(for: initialTarget)
            self.syncedFileTreeTarget = initialTarget
            self.syncedChangesTarget = initialTarget
            self.hasSyncedFileTree = true
            self.hasSyncedChanges = true
        } else if isExpanded && initialModule == .changes {
            self.fileTree = FileTreeSidebarModel()
            self.changes = ProjectSidebarRegistry.shared.changesModel(for: initialTarget)
            self.syncedChangesTarget = initialTarget
            self.hasSyncedChanges = true
        } else {
            self.fileTree = FileTreeSidebarModel()
            self.changes = ChangesSidebarModel()
        }
    }

    func updateChanges(for target: WorkspaceTarget?) {
        guard !hasSyncedChanges || syncedChangesTarget != target else { return }
        syncedChangesTarget = target
        hasSyncedChanges = true
        let nextChanges = ProjectSidebarRegistry.shared.changesModel(for: target)
        if changes !== nextChanges {
            changes = nextChanges
        }
    }

    func updateFileTreeAndChanges(for target: WorkspaceTarget?) {
        if !hasSyncedFileTree || syncedFileTreeTarget != target {
            syncedFileTreeTarget = target
            hasSyncedFileTree = true
            let nextFileTree = ProjectSidebarRegistry.shared.fileTreeModel(for: target)
            if fileTree !== nextFileTree {
                fileTree = nextFileTree
            }
        }
        updateChanges(for: target)
    }
}

struct RightVerticalSidebarContent: View, Equatable {
    @Binding var selectedModule: SidebarModule
    let isExpanded: Bool
    let surfaceID: UUID?
    let rootURL: URL?
    let surface: Ghostty.SurfaceView?
    let syncRevision: UInt64
    let resolveFocusedSurface: () -> Ghostty.SurfaceView?
    let openDirectoryInTerminal: (URL, FileTreeTerminalAction) -> Void

    /// Short coalescing window used on tab switches so frame 0 paints the
    /// terminal canvas at 120Hz and rapid `Cmd+1/2/3` cycling skips
    /// intermediate sidebar rebuilds completely.
    private static let tabSwitchDeferDuration: Duration = .milliseconds(32)

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selectedModule == rhs.selectedModule
            && lhs.isExpanded == rhs.isExpanded
            && lhs.surfaceID == rhs.surfaceID
            && lhs.rootURL == rhs.rootURL
            && lhs.surface === rhs.surface
            && lhs.syncRevision == rhs.syncRevision
    }

    @StateObject private var historyModel: HistorySidebarModel
    @StateObject private var agentHistoryModel: AgentHistorySidebarModel
    @StateObject private var projectModels: RightSidebarProjectModels
    @ObservedObject private var order = RightSidebarOrder.shared
    @State private var liveRootURL: URL?
    @State private var liveWorkspaceTarget: WorkspaceTarget?
    @State private var pendingSyncTask: Task<Void, Never>?

    init(
        selectedModule: Binding<SidebarModule>,
        isExpanded: Bool,
        surfaceID: UUID?,
        rootURL: URL?,
        surface: Ghostty.SurfaceView?,
        syncRevision: UInt64 = 0,
        resolveFocusedSurface: @escaping () -> Ghostty.SurfaceView?,
        openDirectoryInTerminal: @escaping (URL, FileTreeTerminalAction) -> Void
    ) {
        self._selectedModule = selectedModule
        self.isExpanded = isExpanded
        self.surfaceID = surfaceID
        self.rootURL = rootURL
        self.surface = surface
        self.syncRevision = syncRevision
        self.resolveFocusedSurface = resolveFocusedSurface
        self.openDirectoryInTerminal = openDirectoryInTerminal

        let initialModule = selectedModule.wrappedValue
        let initialTarget = WorkspaceTargetResolver.resolve(for: surface)
            ?? rootURL.map(WorkspaceTarget.local)
        let initialRoot = initialTarget?.localURL ?? rootURL

        _liveRootURL = State(initialValue: initialRoot)
        _liveWorkspaceTarget = State(initialValue: initialTarget)
        _projectModels = StateObject(
            wrappedValue: RightSidebarProjectModels(
                initialTarget: initialTarget,
                initialModule: initialModule,
                isExpanded: isExpanded
            )
        )
        _historyModel = StateObject(wrappedValue: {
            let model = HistorySidebarModel()
            model.resolveFocusedSurface = resolveFocusedSurface
            if isExpanded && initialModule == .history {
                model.bind(to: resolveFocusedSurface() ?? surface)
            }
            return model
        }())
        _agentHistoryModel = StateObject(wrappedValue: {
            let model = AgentHistorySidebarModel()
            model.resolveFocusedSurface = resolveFocusedSurface
            if isExpanded && initialModule == .agent {
                model.retarget(surface: resolveFocusedSurface() ?? surface, target: initialTarget)
            }
            return model
        }())
    }

    var body: some View {
        Group {
            if isExpanded {
                expandedContent
            } else {
                compactContent
            }
        }
        .background(surfaceRootObserver)
        .onAppear {
            scheduleActiveModuleSync(immediate: true)
        }
        .onDisappear {
            pendingSyncTask?.cancel()
            pendingSyncTask = nil
        }
        .onChange(of: surfaceID) { _ in
            scheduleActiveModuleSync(immediate: true)
        }
        .onChange(of: rootURL) { _ in
            scheduleActiveModuleSync(immediate: true)
        }
        .onChange(of: syncRevision) { _ in
            scheduleActiveModuleSync(immediate: true)
        }
        .onChange(of: isExpanded) { expanded in
            if expanded {
                scheduleActiveModuleSync(immediate: true)
            } else {
                pendingSyncTask?.cancel()
                pendingSyncTask = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .ghosttyCommandDidFinish)) { note in
            guard isExpanded, let surface else { return }
            let matchesSurface = (note.object as? Ghostty.SurfaceView) === surface
                || (note.userInfo?[Notification.Name.SurfaceIDKey] as? String == surface.id.uuidString)
            guard matchesSurface, liveWorkspaceTarget?.isRemote == true else { return }
            if selectedModule == .fileTree, projectModels.fileTree.isActive { projectModels.fileTree.refreshAll() }
            if selectedModule == .changes, projectModels.changes.isObserving { projectModels.changes.refresh() }
        }
        .onChange(of: selectedModule) { newValue in
            scheduleActiveModuleSync(immediate: true, explicitRefreshFor: newValue)
        }
    }

    /// Coalesces right-sidebar target & model retargeting asynchronously so
    /// switching terminal tabs paints frame 0 immediately without stalling on
    /// inactive modules or SwiftUI row rebuilds.
    private func scheduleActiveModuleSync(
        immediate: Bool,
        explicitRefreshFor moduleOverride: SidebarModule? = nil,
        targetOverride: WorkspaceTarget? = nil,
        useTargetOverride: Bool = false
    ) {
        pendingSyncTask?.cancel()
        guard isExpanded else {
            pendingSyncTask = nil
            return
        }

        let module = moduleOverride ?? selectedModule
        let currentSurface = surface
        let currentRootURL = rootURL

        let applySync: @MainActor () -> Void = {
            let activeSurface = resolveFocusedSurface() ?? currentSurface
            let resolvedTarget: WorkspaceTarget?
            if useTargetOverride {
                resolvedTarget = targetOverride
            } else {
                // Use the destination tab's `currentRootURL` as preferredLogical
                // (never the previous tab's stale `liveRootURL`).
                resolvedTarget = WorkspaceTargetResolver.resolve(
                    for: currentSurface,
                    preferredLogical: currentRootURL?.path
                ) ?? (currentRootURL ?? surfaceRootURL(currentSurface)).map(WorkspaceTarget.local)
            }
            let resolvedRoot = resolvedTarget?.localURL ?? currentRootURL ?? surfaceRootURL(currentSurface)

            if liveRootURL != resolvedRoot {
                liveRootURL = resolvedRoot
            }
            if liveWorkspaceTarget != resolvedTarget {
                liveWorkspaceTarget = resolvedTarget
            }

            switch module {
            case .agent:
                agentHistoryModel.resolveFocusedSurface = resolveFocusedSurface
                agentHistoryModel.retarget(surface: activeSurface, target: resolvedTarget)
            case .changes:
                projectModels.updateChanges(for: resolvedTarget)
                if moduleOverride == .changes, isActiveWindowVisible(for: currentSurface) {
                    projectModels.changes.refresh()
                }
            case .fileTree:
                projectModels.updateFileTreeAndChanges(for: resolvedTarget)
                if moduleOverride == .fileTree,
                   isActiveWindowVisible(for: currentSurface),
                   resolvedTarget?.isRemote == true {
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

        if immediate {
            // Execute synchronously on `@MainActor` (never wrapped in an async
            // `Task` that `.onDisappear` can cancel when AppKit reparents the
            // shared right sidebar across tab windows).
            pendingSyncTask = nil
            applySync()
            return
        }

        pendingSyncTask = Task { @MainActor in
            try? await Task.sleep(for: Self.tabSwitchDeferDuration)
            guard !Task.isCancelled, isExpanded else { return }
            applySync()
        }
    }

    private func isActiveWindowVisible(for targetSurface: Ghostty.SurfaceView?) -> Bool {
        targetSurface?.window?.occlusionState.contains(.visible) == true
            && targetSurface?.window?.isMiniaturized == false
    }

    private var expandedContent: some View {
        VStack(spacing: 0) {
            SidebarModuleTabBar(selectedModule: $selectedModule)

            Divider()

            switch selectedModule {
            case .agent:
                AgentHistoryPanel(model: agentHistoryModel)
            case .changes:
                ChangesPanel(model: projectModels.changes)
            case .fileTree:
                FileTreePanel(
                    model: projectModels.fileTree,
                    changesModel: projectModels.changes,
                    openDirectoryInTerminal: openDirectoryInTerminal
                )
            case .history:
                HistoryPanel(model: historyModel)
            }
        }
    }

    private var compactContent: some View {
        SidebarModuleCompactStrip(
            selectedModule: selectedModule,
            mode: .terminal,
            onSelect: { module in
                selectedModule = module
                withAnimation(.easeInOut(duration: 0.16)) {
                    RightSidebarVisibility.shared.expand()
                }
            }
        )
    }

    @ViewBuilder
    private var surfaceRootObserver: some View {
        if isExpanded, let surface {
            SurfacePwdObserver(
                surface: surface,
                onChange: { newPwd in
                    guard liveWorkspaceTarget?.isRemote != true else { return }
                    let nextTarget = newPwd.map(WorkspaceTarget.local)
                    guard nextTarget != liveWorkspaceTarget else { return }
                    scheduleActiveModuleSync(
                        immediate: false,
                        targetOverride: nextTarget,
                        useTargetOverride: true
                    )
                },
                onTargetChange: { newTarget in
                    guard newTarget != liveWorkspaceTarget else { return }
                    scheduleActiveModuleSync(
                        immediate: false,
                        targetOverride: newTarget,
                        useTargetOverride: true
                    )
                }
            )
        }
    }

    private func surfaceRootURL(_ surface: Ghostty.SurfaceView?) -> URL? {
        WorkspaceTargetResolver.localDirectoryURL(
            for: surface,
            preferredLogical: liveRootURL?.path
        )
    }
}

/// Stateless SwiftUI view for the single shared Right Sidebar owned by
/// `TabGroupChromeCoordinator`.
///
/// All model retargeting (`AgentHistorySidebarModel`, `RightSidebarProjectModels`,
/// `HistorySidebarModel`) is driven directly and synchronously by
/// `SharedRightSidebarState`, eliminating fragile SwiftUI `.onChange` / `.equatable()`
/// indirection across AppKit `NSHostingView` tab reparenting.
struct SharedRightSidebarContentView: View {
    @ObservedObject var state: SharedRightSidebarState
    @ObservedObject private var projectModels: RightSidebarProjectModels
    @ObservedObject private var order = RightSidebarOrder.shared

    init(state: SharedRightSidebarState) {
        self.state = state
        self._projectModels = ObservedObject(wrappedValue: state.projectModels)
    }

    var body: some View {
        Group {
            if state.isExpanded {
                expandedContent
            } else {
                compactContent
            }
        }
    }

    private var expandedContent: some View {
        let activeModule = state.effectiveSelectedModule
        return VStack(spacing: 0) {
            SidebarModuleTabBar(
                selectedModule: Binding(
                    get: { state.effectiveSelectedModule },
                    set: { state.setSelectedModule($0) }
                ),
                mode: state.presentationMode
            )

            Divider()

            switch activeModule {
            case .agent:
                AgentHistoryPanel(model: state.agentHistoryModel)
            case .changes:
                ChangesPanel(model: projectModels.changes)
            case .fileTree:
                FileTreePanel(
                    model: projectModels.fileTree,
                    changesModel: projectModels.changes,
                    openDirectoryInTerminal: state.openDirectoryInTerminal
                )
            case .history:
                HistoryPanel(model: state.historyModel)
            }
        }
    }

    private var compactContent: some View {
        SidebarModuleCompactStrip(
            selectedModule: state.effectiveSelectedModule,
            mode: state.presentationMode,
            onSelect: { module in
                state.setSelectedModule(module)
                withAnimation(.easeInOut(duration: 0.16)) {
                    RightSidebarVisibility.shared.expand()
                }
            }
        )
    }
}

/// A 1px separator that doubles as a drag handle for resizing a sidebar.
///
/// Modeled on `SplitView.Divider`: a thin visible line over a wider transparent
/// hitbox, with the cursor handled by `backport.pointerStyle` (the system manages
/// it) instead of manual `NSCursor.push()/pop()`, whose stack imbalance left the
/// resize cursor stuck. The drag reports an absolute pointer location in the
/// container's coordinate space, so there is no per-drag state to leak — the
/// previous handle accumulated from a captured base width and got "stuck"
/// whenever a drag was cancelled without firing `onEnded`.
struct SidebarResizeHandle: View {
    static let visibleSize: CGFloat = 1
    static let invisibleSize: CGFloat = 7
    static let totalWidth: CGFloat = visibleSize + invisibleSize

    let coordinateSpaceName: String
    let accentColor: Color
    let hairlineColor: Color
    var onDragStateChange: ((Bool) -> Void)?

    /// Called on every drag change with the pointer's location in
    /// `coordinateSpaceName`.
    let onDrag: (CGPoint) -> Void

    @State private var hovering = false
    @State private var isReportingDrag = false
    @GestureState private var dragging = false

    private var isActive: Bool {
        hovering || dragging
    }

    var body: some View {
        ZStack {
            Color.clear
                .frame(width: Self.totalWidth)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle()) // hit-testable hitbox
            Rectangle()
                .fill(isActive ? accentColor.opacity(0.9) : hairlineColor)
                .frame(width: Self.visibleSize)
                .shadow(color: isActive ? accentColor.opacity(0.35) : .clear, radius: 3)
                .frame(maxHeight: .infinity)
        }
        .backport.pointerStyle(.resizeLeftRight)
        .onHover { hovering = $0 }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .named(coordinateSpaceName))
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { value in
                    if !isReportingDrag {
                        isReportingDrag = true
                        onDragStateChange?(true)
                    }
                    onDrag(value.location)
                }
                .onEnded { _ in
                    finishDragIfNeeded()
                }
        )
        .onChange(of: dragging) { _, isDragging in
            // `@GestureState` always resets to `false` if a drag is cancelled
            // without firing `onEnded` (e.g. window focus loss or Cmd+Tab).
            if !isDragging {
                finishDragIfNeeded()
            }
        }
        .onDisappear {
            finishDragIfNeeded()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Resize sidebar")
        .accessibilityAddTraits(.isButton)
    }

    private func finishDragIfNeeded() {
        guard isReportingDrag else { return }
        isReportingDrag = false
        onDragStateChange?(false)
    }
}

enum SidebarDirectoryResolver {
    static let shellNames: Set<String> = [
        "bash", "zsh", "fish", "sh", "dash", "ksh", "nu", "xonsh", "elvish", "tcsh", "csh",
    ]

    /// Returns true when the process is an interactive shell invocation rather
    /// than a non-interactive script (`bash deploy.sh`) or `-c` command runner.
    static func isInteractiveShellInvocation(executable: String?, arguments: [String]) -> Bool {
        guard let executable, !executable.isEmpty else { return false }
        let name = (executable as NSString).lastPathComponent.lowercased()
        guard shellNames.contains(name) else { return false }
        guard !arguments.isEmpty else { return true }

        // Flags that consume the following argv token as an option value rather
        // than a script path.
        let valueTakingFlags: Set<String> = [
            "-o", "+o", "--rcfile", "--init-file", "--config", "-C", "--init-command",
        ]
        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "--" {
                return index + 1 >= arguments.count
            }
            if valueTakingFlags.contains(arg) {
                index += 2
                continue
            }
            if arg.hasPrefix("--") {
                if arg == "--command" || arg.hasPrefix("--command=") {
                    return false
                }
                index += 1
                continue
            }
            if arg.hasPrefix("-"), arg.count > 1 {
                let flags = arg.dropFirst()
                // `-c`, `-lc`, `-ic`, etc. execute a command string rather than
                // acting as the terminal's interactive shell.
                if flags.contains("c") {
                    return false
                }
                // Short flag clusters ending in `o` (e.g. `-euo pipefail`) consume
                // the next argument as the option name.
                if flags.last == "o" {
                    index += 2
                    continue
                }
                index += 1
                continue
            }
            if arg.hasPrefix("+"), arg.count > 1 {
                if arg.last == "o" {
                    index += 2
                    continue
                }
                index += 1
                continue
            }
            // Any remaining positional argument is a script file path.
            return false
        }
        return true
    }

    /// Resolves the stable local working directory for right-sidebar panels
    /// (File Tree, Git Changes, Agent History).
    ///
    /// Prefers `terminalShell` (the kernel cwd of the PTY's own root
    /// interactive shell) so child scripts (`bash deploy.sh`, `sh -c ...`) and
    /// subshells (`(cd subdir && ...)`) cannot hijack the sidebar directory or
    /// trigger spurious session reloads even when they emit OSC 7. When a
    /// logical symlinked `reported` or `preferredLogical` path resolves to the
    /// same real directory as `terminalShell`, the logical path is preserved.
    static func directory(
        reported: String?,
        foreground: String?,
        executable: String?,
        terminalShell: String? = nil,
        preferredLogical: String? = nil
    ) -> String? {
        let isSSHForeground = executable.map {
            ($0 as NSString).lastPathComponent.lowercased() == "ssh"
        } ?? false
        if !isSSHForeground, let terminalShell, !terminalShell.isEmpty {
            if let reported, !reported.isEmpty, sameRealPath(reported, terminalShell) {
                return reported
            }
            if let preferredLogical, !preferredLogical.isEmpty,
               sameRealPath(preferredLogical, terminalShell) {
                return preferredLogical
            }
            return terminalShell
        }
        if let reported, !reported.isEmpty { return reported }
        return foreground
    }

    private static func sameRealPath(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        let leftCanonical = URL(fileURLWithPath: lhs).resolvingSymlinksInPath().path
        let rightCanonical = URL(fileURLWithPath: rhs).resolvingSymlinksInPath().path
        return leftCanonical == rightCanonical
    }
}

private struct SurfacePwdObserver: View {
    @ObservedObject var surface: Ghostty.SurfaceView
    let onChange: (URL?) -> Void
    var onTargetChange: ((WorkspaceTarget?) -> Void)? = nil

    @State private var lastURL: URL?
    @State private var lastTarget: WorkspaceTarget?
    @State private var coalescer = BoundedEventCoalescer(
        delay: .milliseconds(100),
        maximumDelay: .milliseconds(500))

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear { updateDirectory() }
            .onDisappear { coalescer.cancel() }
            .onChange(of: surface.id) { _ in
                // Tab switches already retarget the right sidebar immediately via
                // `RightVerticalSidebarContent`. Silently resync our baseline here
                // without firing a stale 100ms delayed bounce back into the sidebar.
                coalescer.cancel()
                let nextTarget = WorkspaceTargetResolver.resolve(for: surface)
                lastTarget = nextTarget
                lastURL = nextTarget?.localURL
            }
            .onChange(of: surface.pwd) { _ in scheduleUpdate() }
            .onChange(of: surface.remotePwd) { _ in scheduleUpdate() }
            .onReceive(NotificationCenter.default.publisher(for: .ghosttySurfaceWorkingDirectory)) { note in
                if notificationBelongsToSurface(note) { scheduleUpdate() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .ghosttySurfaceRemoteWorkingDirectory)) { note in
                if notificationBelongsToSurface(note) { scheduleUpdate() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .ghosttyCommandDidFinish)) { note in
                if notificationBelongsToSurface(note) { scheduleUpdate() }
            }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name.agentSessionStateDidChange)) { note in
                if notificationBelongsToSurface(note) { scheduleUpdate() }
            }
    }

    private func scheduleUpdate() {
        coalescer.submit { updateDirectory() }
    }

    private func notificationBelongsToSurface(_ note: Notification) -> Bool {
        if let posted = note.object as? Ghostty.SurfaceView { return posted === surface }
        if let postedID = note.object as? String { return postedID == surface.id.uuidString }
        if let surfaceIDs = note.userInfo?[Notification.Name.agentSessionSurfaceIDsKey]
            as? [String] {
            return surfaceIDs.contains(surface.id.uuidString)
        }
        let keys = [Notification.Name.SurfaceIDKey, "surfaceId", "surfaceID"]
        return keys.contains { note.userInfo?[$0] as? String == surface.id.uuidString }
    }

    private func updateDirectory() {
        let target = WorkspaceTargetResolver.resolve(
            for: surface,
            preferredLogical: lastURL?.path
        )
        if target != lastTarget {
            lastTarget = target
            onTargetChange?(target)
        }
        let url = target?.localURL
        guard url != lastURL else { return }
        lastURL = url
        onChange(url)
    }
}

@MainActor
final class FileTreeDirectoryWatcher {
    private static let eventQueue = DispatchQueue(
        label: "dev.adeck.filetree.fsevents",
        qos: .utility
    )
    private static let maxDetailedEventsPerBurst = 256

    private nonisolated(unsafe) var stream: FSEventStreamRef?
    private let onChange: (Set<String>, Bool) -> Void

    convenience init(rootURL: URL, onChange: @escaping (Set<String>, Bool) -> Void) {
        self.init(rootURLs: [rootURL], onChange: onChange)
    }

    init(rootURLs: [URL], onChange: @escaping (Set<String>, Bool) -> Void) {
        self.onChange = onChange
        var seen = Set<String>()
        let rootPaths = rootURLs
            .map { $0.resolvingSymlinksInPath().path }
            .filter { seen.insert($0).inserted }
        guard !rootPaths.isEmpty else { return }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil)
        let flags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagWatchRoot
        stream = FSEventStreamCreate(
            nil,
            { _, info, count, rawPaths, flags, _ in
                guard let info else { return }
                let watcher = Unmanaged<FileTreeDirectoryWatcher>.fromOpaque(info).takeUnretainedValue()
                // Large build/install bursts collapse into a single rescan off the main
                // thread instead of running thousands of synchronous `lstat` calls.
                if count > FileTreeDirectoryWatcher.maxDetailedEventsPerBurst {
                    DispatchQueue.main.async { [weak watcher] in
                        watcher?.deliverChange([], rescan: true)
                    }
                    return
                }
                guard let paths = unsafeBitCast(rawPaths, to: NSArray.self) as? [String] else { return }
                let rescanFlags = UInt32(kFSEventStreamEventFlagMustScanSubDirs
                    | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
                    | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagEventIdsWrapped)
                var directories = Set<String>()
                var rescan = false
                for index in 0..<count {
                    rescan = rescan || flags[index] & rescanFlags != 0
                    let url = URL(fileURLWithPath: paths[index]).standardizedFileURL
                    directories.insert(url.deletingLastPathComponent().resolvingSymlinksInPath().path)
                    if flags[index] & UInt32(kFSEventStreamEventFlagItemIsDir) != 0 {
                        directories.insert(url.resolvingSymlinksInPath().path)
                    }
                }
                DispatchQueue.main.async { [weak watcher] in
                    watcher?.deliverChange(directories, rescan: rescan)
                }
            },
            &context, rootPaths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.25, FSEventStreamCreateFlags(flags))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, Self.eventQueue)
            if !FSEventStreamStart(stream) { stop() }
        }
    }

    private func deliverChange(_ directories: Set<String>, rescan: Bool) {
        guard stream != nil else { return }
        onChange(directories, rescan)
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}

struct FileTreeActivityObserver: NSViewRepresentable {
    let model: FileTreeSidebarModel
    let changesModel: ChangesSidebarModel

    func makeNSView(context: Context) -> ActivityView { ActivityView() }

    func updateNSView(_ view: ActivityView, context: Context) {
        view.bind(fileTreeModel: model, changesModel: changesModel)
        // Defer activity sync out of SwiftUI's updateNSView graph pass so
        // @Published mutations never re-enter GraphHost.
        view.scheduleActivityUpdate()
    }

    static func dismantleNSView(_ view: ActivityView, coordinator: ()) {
        view.tearDown()
    }

    final class ActivityView: NSView {
        private weak var model: FileTreeSidebarModel?
        private weak var changesModel: ChangesSidebarModel?
        private weak var observedWindow: NSWindow?
        private var observers: [NSObjectProtocol] = []
        private var pendingWindowActivityUpdate: DispatchWorkItem?
        private var activeTreeOwnerID: String?
        private var activeChangesOwnerID: String?

        deinit {
            removeWindowObservers()
            if let ownerID = activeTreeOwnerID, let model {
                Task { @MainActor [weak model] in
                    model?.setActive(false, owner: ownerID)
                }
            }
            if let ownerID = activeChangesOwnerID, let changesModel {
                Task { @MainActor [weak changesModel] in
                    changesModel?.stopObserving(owner: ownerID)
                }
            }
        }

        func bind(fileTreeModel nextTree: FileTreeSidebarModel, changesModel nextChanges: ChangesSidebarModel) {
            if model !== nextTree {
                detachTreeModelAsynchronously()
                model = nextTree
            }
            if changesModel !== nextChanges {
                detachChangesModelAsynchronously()
                changesModel = nextChanges
            }
        }

        func tearDown() {
            pendingWindowActivityUpdate?.cancel()
            pendingWindowActivityUpdate = nil
            removeWindowObservers()
            // Defer model teardown out of dismantleNSView because
            // NSHostingView.deinit runs dismantleNSView while
            // GraphHost.invalidate() holds exclusive access to the graph.
            detachTreeModelAsynchronously()
            detachChangesModelAsynchronously()
            model = nil
            changesModel = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            rebindWindowObservers()
            // Coalesce across synchronous reparenting so tab switches do not
            // tear down and restart file-tree/git watchers on transient nil.
            scheduleActivityUpdate()
        }

        override func viewDidHide() {
            super.viewDidHide()
            scheduleActivityUpdate()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            scheduleActivityUpdate()
        }

        func scheduleActivityUpdate() {
            pendingWindowActivityUpdate?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingWindowActivityUpdate = nil
                self.updateActivity()
            }
            pendingWindowActivityUpdate = work
            DispatchQueue.main.async(execute: work)
        }

        private func detachTreeModelAsynchronously() {
            guard let ownerID = activeTreeOwnerID else { return }
            activeTreeOwnerID = nil
            guard let modelToStop = model else { return }
            DispatchQueue.main.async { [weak modelToStop] in
                modelToStop?.setActive(false, owner: ownerID)
            }
        }

        private func detachChangesModelAsynchronously() {
            guard let ownerID = activeChangesOwnerID else { return }
            activeChangesOwnerID = nil
            guard let modelToStop = changesModel else { return }
            DispatchQueue.main.async { [weak modelToStop] in
                modelToStop?.stopObserving(owner: ownerID)
            }
        }

        func updateActivity() {
            let visible: Bool
            if let window {
                visible = window.occlusionState.contains(.visible)
                    && !window.isMiniaturized
                    && !isHiddenOrHasHiddenAncestor
            } else {
                visible = false
            }

            if visible {
                if activeTreeOwnerID == nil {
                    let ownerID = "fileTree:\(UUID().uuidString)"
                    activeTreeOwnerID = ownerID
                    model?.setActive(true, owner: ownerID)
                }
                if activeChangesOwnerID == nil {
                    let ownerID = "fileTreeGit:\(UUID().uuidString)"
                    activeChangesOwnerID = ownerID
                    changesModel?.startObserving(owner: ownerID)
                }
            } else {
                if let ownerID = activeTreeOwnerID {
                    activeTreeOwnerID = nil
                    model?.setActive(false, owner: ownerID)
                }
                if let ownerID = activeChangesOwnerID {
                    activeChangesOwnerID = nil
                    changesModel?.stopObserving(owner: ownerID)
                }
            }
        }

        private func rebindWindowObservers() {
            guard observedWindow !== window else { return }
            removeWindowObservers()
            observedWindow = window
            guard let window else { return }
            let names: [Notification.Name] = [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
            ]
            for name in names {
                observers.append(
                    NotificationCenter.default.addObserver(
                        forName: name,
                        object: window,
                        queue: .main
                    ) { [weak self] _ in
                        self?.scheduleActivityUpdate()
                    }
                )
            }
        }

        private func removeWindowObservers() {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers.removeAll()
            observedWindow = nil
        }
    }
}

private enum FileTreeFlatRow: Identifiable {
    case projectHeader(
        id: String,
        group: FileTreeProjectGroup,
        isExpanded: Bool
    )
    case node(
        id: String,
        node: FileTreeNode,
        chainNodes: [FileTreeNode],
        displayName: String,
        depth: Int,
        isExpanded: Bool,
        projectRootURL: URL?
    )
    case statusMessage(
        id: String,
        text: String,
        depth: Int,
        isError: Bool,
        isLoading: Bool
    )

    var id: String {
        switch self {
        case .projectHeader(let id, _, _),
             .node(let id, _, _, _, _, _, _),
             .statusMessage(let id, _, _, _, _):
            return id
        }
    }
}

private struct FileTreePanel: View {
    @ObservedObject var model: FileTreeSidebarModel
    @ObservedObject var changesModel: ChangesSidebarModel
    let openDirectoryInTerminal: (URL, FileTreeTerminalAction) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("fileTree.compactFolders") private var compactFolders = true
    @State private var isSearchVisible = false
    @State private var searchFocusTrigger = 0
    @FocusState private var isSearchFieldFocused: Bool

    private var palette: WincGitPalette {
        WincGitPalette.forSidebar(colorScheme)
    }

    private var rootDisplayName: String {
        model.currentRootURL?.lastPathComponent ?? String(localized: "Files")
    }

    var body: some View {
        let _ = model.treeRevision
        VStack(alignment: .leading, spacing: 0) {
            wincHeader
            if isSearchVisible || model.hasSearchQuery {
                searchBar
            }
            Rectangle().fill(palette.border).frame(height: 1)

            content
        }
        .background(palette.sidebarBg)
        .background(
            FileTreeActivityObserver(model: model, changesModel: changesModel)
                .frame(width: 0, height: 0)
        )
    }

    // MARK: Winc Project Header + Toolbar

    private var wincHeader: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Text(rootDisplayName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let endpoint = model.remoteEndpoint {
                        Text(endpoint.formattedHostLabel)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(palette.textDim)
                            .lineLimit(1)
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .help(model.currentRootURL?.path(percentEncoded: false) ?? rootDisplayName)
            .lazyAppKitContextMenu {
                guard let rootURL = model.currentRootURL else { return nil }
                if model.remoteEndpoint == nil {
                    return WorkspaceProjectAppKitMenuBuilder.makeProjectMenu(
                        target: WorkspaceProjectMenuTarget(
                            url: rootURL,
                            displayName: rootDisplayName,
                            gitContext: .init(additionalProjects: model.projectGroups.map(\.project)),
                            openDirectoryOverride: openDirectoryInTerminal,
                            subProjectAdd: WorkspaceSubProjectAddContext(
                                workspaceRootURL: rootURL,
                                onAdded: { _ in model.refreshAll() }
                            )
                        ),
                        extraMiddle: { menu in
                            menu.addItem(.separator())
                            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                                title: String(localized: "New File..."),
                                symbol: "doc.badge.plus"
                            ) {
                                FileTreeOperationAlert.prompt(
                                    title: String(localized: "New File..."),
                                    actionTitle: String(localized: "Create"),
                                    initialValue: ""
                                ) { name in
                                    FileTreeItemOperations.createFile(named: name, in: rootURL, model: model)
                                }
                            })
                            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                                title: String(localized: "New Folder..."),
                                symbol: "folder.badge.plus"
                            ) {
                                FileTreeOperationAlert.prompt(
                                    title: String(localized: "New Folder..."),
                                    actionTitle: String(localized: "Create"),
                                    initialValue: ""
                                ) { name in
                                    FileTreeItemOperations.createFolder(named: name, in: rootURL, model: model)
                                }
                            })
                        },
                        extraBottom: { menu in
                            menu.addItem(.separator())
                            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                                title: String(localized: "Refresh"),
                                symbol: "arrow.clockwise"
                            ) {
                                model.refreshAll()
                            })
                        }
                    )
                } else {
                    let menu = NSMenu()
                    menu.autoenablesItems = false
                    menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                        title: String(localized: "Copy Path"),
                        symbol: "doc.on.doc"
                    ) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(rootURL.path(percentEncoded: false), forType: .string)
                    })
                    menu.addItem(.separator())
                    menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                        title: String(localized: "New File..."),
                        symbol: "doc.badge.plus"
                    ) {
                        FileTreeOperationAlert.prompt(
                            title: String(localized: "New File..."),
                            actionTitle: String(localized: "Create"),
                            initialValue: ""
                        ) { name in
                            FileTreeItemOperations.createFile(named: name, in: rootURL, model: model)
                        }
                    })
                    menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                        title: String(localized: "New Folder..."),
                        symbol: "folder.badge.plus"
                    ) {
                        FileTreeOperationAlert.prompt(
                            title: String(localized: "New Folder..."),
                            actionTitle: String(localized: "Create"),
                            initialValue: ""
                        ) { name in
                            FileTreeItemOperations.createFolder(named: name, in: rootURL, model: model)
                        }
                    })
                    menu.addItem(.separator())
                    menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                        title: String(localized: "Refresh"),
                        symbol: "arrow.clockwise"
                    ) {
                        model.refreshAll()
                    })
                    return menu
                }
            }

            HStack(spacing: 2) {
                WincHeaderIconButton(
                    systemName: "magnifyingglass",
                    active: isSearchVisible || model.hasSearchQuery,
                    spinning: false,
                    help: String(localized: "Search Files"),
                    palette: palette
                ) {
                    if isSearchVisible && !model.hasSearchQuery {
                        isSearchVisible = false
                    } else if isSearchVisible && model.hasSearchQuery {
                        model.searchQuery = ""
                        isSearchVisible = false
                    } else {
                        isSearchVisible = true
                        searchFocusTrigger &+= 1
                    }
                }

                WincHeaderIconButton(
                    systemName: compactFolders ? "rectangle.compress.vertical" : "rectangle.expand.vertical",
                    active: compactFolders,
                    spinning: false,
                    help: compactFolders
                        ? String(localized: "Compact Folders: On")
                        : String(localized: "Compact Folders: Off"),
                    palette: palette
                ) {
                    compactFolders.toggle()
                }

                WincHeaderIconButton(
                    systemName: "arrow.down.right.and.arrow.up.left",
                    active: false,
                    spinning: false,
                    help: String(localized: "Collapse All"),
                    palette: palette
                ) {
                    model.collapseAll()
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(palette.headerBg)
    }

    private var searchBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textDim)

                TextField("Search files", text: $model.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.text)
                    .focused($isSearchFieldFocused)
                    .onExitCommand {
                        if model.hasSearchQuery {
                            model.searchQuery = ""
                        } else {
                            isSearchVisible = false
                            isSearchFieldFocused = false
                        }
                    }

                AgentSearchOptionButton(
                    label: "Aa",
                    tooltip: "Match Case",
                    isEnabled: $model.searchOptions.matchCase
                )
                AgentSearchOptionButton(
                    label: "ab",
                    tooltip: "Match Whole Word",
                    showsWholeWordBracket: true,
                    isEnabled: $model.searchOptions.matchWholeWord
                )
                AgentSearchOptionButton(
                    label: ".*",
                    tooltip: "Use Regular Expression",
                    isEnabled: $model.searchOptions.useRegularExpression
                )

                if model.isSearching {
                    ProgressView()
                        .controlSize(.mini)
                } else if model.hasSearchQuery {
                    Button {
                        model.searchQuery = ""
                        searchFocusTrigger &+= 1
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textDim)
                    }
                    .buttonStyle(.plain)
                    .help("Clear Search")
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(palette.cardBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(
                        model.searchError == nil
                            ? (isSearchFieldFocused ? palette.accent.opacity(0.65) : palette.border)
                            : Color.red.opacity(0.8),
                        lineWidth: 1
                    )
            )
            .autoFocusOnAppear(
                $isSearchFieldFocused,
                enabled: searchFocusTrigger > 0,
                reassertOnReappear: false,
                trigger: searchFocusTrigger
            )

            if let searchError = model.searchError {
                Text(searchError)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 4)
            }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 7)
    }

    // MARK: Flat Visible Row Builder (Winc-Style Compact Chains + Safety Cap)

    private func buildFlatRows() -> [FileTreeFlatRow] {
        var rows: [FileTreeFlatRow] = []

        func appendNodes(
            _ nodes: [FileTreeNode],
            depth: Int,
            projectRootURL: URL?
        ) {
            for node in nodes {
                var displayName = node.name
                var leaf = node
                var chain: [FileTreeNode] = [node]

                // Compact single-child directory chains (`src/core/utils`) matching Winc.
                if compactFolders && leaf.isExpandable {
                    while leaf.didLoadChildren,
                          !leaf.isLoading,
                          !leaf.isTruncated,
                          leaf.errorMessage == nil,
                          leaf.children.count == 1,
                          let onlyChild = leaf.children.first,
                          onlyChild.isExpandable {
                        displayName += "/\(onlyChild.name)"
                        chain.append(onlyChild)
                        leaf = onlyChild
                    }
                }

                let isExpanded = leaf.isExpandable && chain.allSatisfy { model.isExpanded($0) }
                rows.append(.node(
                    id: leaf.id,
                    node: leaf,
                    chainNodes: chain,
                    displayName: displayName,
                    depth: depth,
                    isExpanded: isExpanded,
                    projectRootURL: projectRootURL
                ))

                guard isExpanded else { continue }
                if let err = leaf.errorMessage {
                    rows.append(.statusMessage(
                        id: "err::\(leaf.id)",
                        text: err,
                        depth: depth + 1,
                        isError: true,
                        isLoading: false
                    ))
                } else if leaf.isLoading && leaf.children.isEmpty {
                    rows.append(.statusMessage(
                        id: "load::\(leaf.id)",
                        text: String(localized: "Reading directory"),
                        depth: depth + 1,
                        isError: false,
                        isLoading: true
                    ))
                } else if leaf.children.isEmpty {
                    rows.append(.statusMessage(
                        id: "empty::\(leaf.id)",
                        text: String(localized: "Empty directory"),
                        depth: depth + 1,
                        isError: false,
                        isLoading: false
                    ))
                } else {
                    appendNodes(leaf.children, depth: depth + 1, projectRootURL: projectRootURL)
                    if leaf.isTruncated {
                        rows.append(.statusMessage(
                            id: "trunc::\(leaf.id)",
                            text: String(format: String(localized: "Showing first %lld items"), FileTreeEntry.maxDirectoryEntries),
                            depth: depth + 1,
                            isError: false,
                            isLoading: false
                        ))
                    }
                }
            }
        }

        if model.isMultiProject {
            for group in model.projectGroups {
                let isExpanded = model.isProjectGroupExpanded(group)
                rows.append(.projectHeader(
                    id: "proj::\(group.id)",
                    group: group,
                    isExpanded: isExpanded
                ))
                guard isExpanded else { continue }
                if let err = group.errorMessage {
                    rows.append(.statusMessage(
                        id: "proj-err::\(group.id)",
                        text: err,
                        depth: 1,
                        isError: true,
                        isLoading: false
                    ))
                } else if group.isLoading && group.children.isEmpty {
                    rows.append(.statusMessage(
                        id: "proj-load::\(group.id)",
                        text: String(localized: "Reading directory"),
                        depth: 1,
                        isError: false,
                        isLoading: true
                    ))
                } else if group.children.isEmpty {
                    rows.append(.statusMessage(
                        id: "proj-empty::\(group.id)",
                        text: String(localized: "Empty directory"),
                        depth: 1,
                        isError: false,
                        isLoading: false
                    ))
                } else {
                    appendNodes(group.children, depth: 1, projectRootURL: group.project.url)
                    if group.isTruncated {
                        rows.append(.statusMessage(
                            id: "proj-trunc::\(group.id)",
                            text: String(format: String(localized: "Showing first %lld items"), FileTreeEntry.maxDirectoryEntries),
                            depth: 1,
                            isError: false,
                            isLoading: false
                        ))
                    }
                }
            }
        } else {
            appendNodes(model.children, depth: 0, projectRootURL: nil)
            if model.isRootTruncated {
                rows.append(.statusMessage(
                    id: "root-trunc",
                    text: String(format: String(localized: "Showing first %lld items"), FileTreeEntry.maxDirectoryEntries),
                    depth: 0,
                    isError: false,
                    isLoading: false
                ))
            }
        }

        return rows
    }

    @ViewBuilder
    private var content: some View {
        let gitState = changesModel.fileTreeGitState
        if model.hasSearchQuery && model.isSearching {
            FileTreeMessageView(
                title: "Searching files…",
                systemImage: "magnifyingglass",
                message: nil,
                showsProgress: true
            )
        } else if model.hasSearchQuery,
                  model.searchError == nil,
                  model.searchResults.isEmpty {
            FileTreeMessageView(
                title: "No matching files",
                systemImage: "magnifyingglass",
                message: String(localized: "Try another keyword.")
            )
        } else if model.hasSearchQuery, model.searchError == nil {
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 1) {
                    if model.isMultiProject {
                        ForEach(groupedSearchResults) { section in
                            HStack(spacing: 6) {
                                Text(section.title)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.textMuted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                Text("\(section.results.count)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(palette.textDim)
                            }
                            .padding(.horizontal, 10)
                            .padding(.top, 6)
                            .padding(.bottom, 3)

                            ForEach(section.results) { result in
                                FileTreeSearchRow(
                                    model: model,
                                    result: result,
                                    gitState: gitState,
                                    palette: palette,
                                    openDirectoryInTerminal: openDirectoryInTerminal
                                )
                            }
                        }
                    } else {
                        ForEach(model.searchResults) { result in
                            FileTreeSearchRow(
                                model: model,
                                result: result,
                                gitState: gitState,
                                palette: palette,
                                openDirectoryInTerminal: openDirectoryInTerminal
                            )
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                model.clearSelection()
            }
        } else if !model.isMultiProject && model.isLoading {
            FileTreeMessageView(
                title: "Reading directory",
                systemImage: "folder",
                message: nil,
                showsProgress: true
            )
        } else if !model.isMultiProject, let errorMessage = model.errorMessage {
            FileTreeMessageView(
                title: "Unable to read directory",
                systemImage: "exclamationmark.triangle",
                message: errorMessage
            )
            .contextMenu {
                if model.currentRootURL != nil {
                    Button("Refresh") {
                        model.refreshAll()
                    }
                }
            }
        } else if !model.isMultiProject && model.children.isEmpty {
            FileTreeMessageView(
                title: "Directory is empty",
                systemImage: "folder",
                message: nil
            )
            .contextMenu {
                if let rootURL = model.currentRootURL {
                    FileTreeRootContextMenu(model: model, rootURL: rootURL)
                }
            }
        } else {
            let rows = buildFlatRows()
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(rows) { row in
                        renderRow(row, gitState: gitState)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                model.clearSelection()
            }
            .contextMenu {
                if let rootURL = model.currentRootURL {
                    FileTreeRootContextMenu(model: model, rootURL: rootURL)
                }
            }
        }
    }

    @ViewBuilder
    private func renderRow(_ row: FileTreeFlatRow, gitState: FileTreeGitState) -> some View {
        switch row {
        case .projectHeader(_, let group, let isExpanded):
            WincFileTreeProjectHeaderRow(
                model: model,
                group: group,
                isExpanded: isExpanded,
                isDirty: gitState.isDirectoryDirty(absolutePath: group.project.url.standardizedFileURL.path),
                palette: palette,
                openDirectoryInTerminal: openDirectoryInTerminal
            )

        case .node(_, let node, let chainNodes, let displayName, let depth, let isExpanded, let projectRootURL):
            let absPath = node.url.standardizedFileURL.path
            let gitFile = node.isExpandable ? nil : gitState.status(forAbsolutePath: absPath)
            let isDirDirty = node.isExpandable && gitState.isDirectoryDirty(absolutePath: absPath)
            let isIgnored = gitState.isIgnored(absolutePath: absPath)
            WincFileTreeRowView(
                model: model,
                node: node,
                chainNodes: chainNodes,
                displayName: displayName,
                depth: depth,
                isExpanded: isExpanded,
                isSelected: model.selectedNodeID == node.id,
                gitFile: gitFile,
                isDirDirty: isDirDirty,
                isIgnored: isIgnored,
                projectRootURL: projectRootURL,
                palette: palette,
                openDirectoryInTerminal: openDirectoryInTerminal
            )

        case .statusMessage(_, let text, let depth, let isError, let isLoading):
            HStack(spacing: 6) {
                if isLoading {
                    // Pure SwiftUI indicator avoids hosting AppKit ProgressView inside
                    // LazyVStack on macOS 26.
                    Image(systemName: "arrow.trianglehead.2.clockwise")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(palette.textDim)
                } else if isError {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.orange)
                }
                Text(text)
                    .font(.system(size: 11))
                    .foregroundStyle(isError ? palette.textMuted : palette.textDim)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
            }
            .padding(.leading, CGFloat(depth) * 14 + 24)
            .frame(height: 22)
        }
    }

    private struct SearchSection: Identifiable {
        let id: String
        let title: String
        let results: [FileTreeSearchResult]
    }

    private var groupedSearchResults: [SearchSection] {
        var order: [String] = []
        var titles: [String: String] = [:]
        var buckets: [String: [FileTreeSearchResult]] = [:]
        for result in model.searchResults {
            let groupID = result.projectGroupID ?? "__root__"
            if buckets[groupID] == nil {
                order.append(groupID)
                titles[groupID] = result.projectName ?? model.currentRootURL?.lastPathComponent ?? ""
                buckets[groupID] = []
            }
            buckets[groupID]?.append(result)
        }
        return order.compactMap { id in
            guard let items = buckets[id], let title = titles[id] else { return nil }
            return SearchSection(id: id, title: title, results: items)
        }
    }
}

private struct WincFileTreeProjectHeaderRow: View {
    @ObservedObject var model: FileTreeSidebarModel
    @ObservedObject var group: FileTreeProjectGroup
    let isExpanded: Bool
    let isDirty: Bool
    let palette: WincGitPalette
    let openDirectoryInTerminal: (URL, FileTreeTerminalAction) -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if group.isLoading {
                    // Pure SwiftUI indicator avoids hosting AppKit ProgressView inside
                    // LazyVStack on macOS 26.
                    Image(systemName: "arrow.trianglehead.2.clockwise")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(palette.textDim)
                } else {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(palette.textDim)
                }
            }
            .frame(width: 12, height: 14)

            if !group.project.exists {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.orange)
                    .frame(width: 15)
            }

            Text(group.project.name)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .truncationMode(.middle)

            if group.project.isPrimary {
                Text("Current")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(palette.accent)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(palette.accent.opacity(0.14)))
                    .fixedSize()
            } else if !group.project.exists {
                Text("Missing")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(Color.orange)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.orange.opacity(0.14)))
                    .fixedSize()
            }

            Spacer(minLength: 4)

            if isDirty {
                Circle()
                    .fill(palette.gitModified)
                    .frame(width: 6, height: 6)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 26)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered ? palette.hoverBg : palette.cardBg)
        )
        .padding(.top, 3)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture {
            withAnimation(.easeOut(duration: 0.08)) {
                model.toggleProjectGroupExpanded(group)
            }
        }
        .lazyAppKitContextMenu {
            buildProjectContextMenu()
        }
        .help(group.project.path)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(group.project.name)
    }

    @MainActor
    private func buildProjectContextMenu() -> NSMenu {
        let subProjectAdd: WorkspaceSubProjectAddContext? = {
            guard group.project.isPrimary,
                  let rootURL = model.currentRootURL else { return nil }
            return WorkspaceSubProjectAddContext(
                workspaceRootURL: rootURL,
                onAdded: { _ in model.refreshAll() }
            )
        }()
        let subProjectRename: WorkspaceSubProjectRenameContext? = {
            guard !group.project.isPrimary,
                  let rootURL = model.currentRootURL else { return nil }
            return WorkspaceSubProjectRenameContext(
                project: group.project,
                workspaceRootURL: rootURL,
                onRenamed: { model.refreshAll() }
            )
        }()
        let subProjectRemove: WorkspaceSubProjectRemoveContext? = {
            guard !group.project.isPrimary,
                  let rootURL = model.currentRootURL else { return nil }
            return WorkspaceSubProjectRemoveContext(
                project: group.project,
                workspaceRootURL: rootURL,
                onRemoved: { model.refreshAll() }
            )
        }()
        return WorkspaceProjectAppKitMenuBuilder.makeProjectMenu(
            target: WorkspaceProjectMenuTarget(
                project: group.project,
                gitContext: .init(additionalProjects: model.projectGroups.map(\.project)),
                openDirectoryOverride: openDirectoryInTerminal,
                subProjectAdd: subProjectAdd,
                subProjectRename: subProjectRename,
                subProjectRemove: subProjectRemove
            ),
            extraMiddle: { menu in
                menu.addItem(.separator())
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "New File..."),
                    symbol: "doc.badge.plus"
                ) {
                    FileTreeOperationAlert.prompt(
                        title: String(localized: "New File..."),
                        actionTitle: String(localized: "Create"),
                        initialValue: ""
                    ) { name in
                        FileTreeItemOperations.createFile(named: name, in: group.project.url, model: model)
                    }
                })
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "New Folder..."),
                    symbol: "folder.badge.plus"
                ) {
                    FileTreeOperationAlert.prompt(
                        title: String(localized: "New Folder..."),
                        actionTitle: String(localized: "Create"),
                        initialValue: ""
                    ) { name in
                        FileTreeItemOperations.createFolder(named: name, in: group.project.url, model: model)
                    }
                })
            },
            extraBottom: { menu in
                menu.addItem(.separator())
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Refresh"),
                    symbol: "arrow.clockwise"
                ) {
                    model.refreshAll()
                })
            }
        )
    }
}

private struct WincFileTreeRowView: View {
    @ObservedObject var model: FileTreeSidebarModel
    let node: FileTreeNode
    let chainNodes: [FileTreeNode]
    let displayName: String
    let depth: Int
    let isExpanded: Bool
    let isSelected: Bool
    let gitFile: GitChangedFile?
    let isDirDirty: Bool
    let isIgnored: Bool
    var projectRootURL: URL?
    let palette: WincGitPalette
    let openDirectoryInTerminal: (URL, FileTreeTerminalAction) -> Void

    @State private var isHovered = false

    private var labelColor: Color {
        if let gitFile {
            return palette.statusColor(for: gitFile.diffReviewStatus)
        }
        if isIgnored {
            return palette.textDim
        }
        return palette.text
    }

    var body: some View {
        HStack(spacing: 0) {
            // 1px vertical indent guides matching Winc's `draw_indent_guides`.
            if depth > 0 {
                HStack(spacing: 0) {
                    ForEach(0..<depth, id: \.self) { _ in
                        ZStack(alignment: .leading) {
                            Color.clear.frame(width: 14)
                            Rectangle()
                                .fill(palette.indentGuide)
                                .frame(width: 1)
                                .padding(.leading, 5)
                        }
                    }
                }
            }

            HStack(spacing: 5) {
                Group {
                    if node.isLoading {
                        // Pure SwiftUI indicator avoids hosting AppKit ProgressView inside
                        // LazyVStack on macOS 26.
                        Image(systemName: "arrow.trianglehead.2.clockwise")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                    } else if node.isExpandable {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 11, height: 14)

                if node.isExpandable {
                    Image(systemName: isExpanded ? "folder.fill" : "folder")
                        .font(.system(size: 11.5))
                        .foregroundStyle(
                            isIgnored
                                ? palette.textDim.opacity(0.65)
                                : (isExpanded ? palette.accent.opacity(0.85) : palette.textMuted)
                        )
                        .frame(width: 16, height: 16)
                } else {
                    WincFileTypeIcon(fileName: node.name, isDark: palette.isDark)
                        .opacity(isIgnored ? 0.5 : 1.0)
                }

                Text(displayName)
                    .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(labelColor)
                    .opacity(isIgnored && gitFile == nil ? 0.62 : 1.0)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                if node.isSymlink {
                    Image(systemName: "arrow.turn.up.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(palette.textDim)
                        .help(String(localized: "Symbolic Link"))
                }

                if let gitFile {
                    Text(gitFile.wincStatusLetter)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.statusColor(for: gitFile.diffReviewStatus))
                        .frame(width: 13, alignment: .center)
                } else if isDirDirty {
                    Circle()
                        .fill(palette.gitModified)
                        .frame(width: 6, height: 6)
                        .padding(.trailing, 3)
                }
            }
            .padding(.leading, 6)
            .padding(.trailing, 6)
        }
        .frame(height: 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? palette.selectedBg : (isHovered ? palette.hoverBg : Color.clear))
        )
        .contentShape(Rectangle())
        .onAppear {
            if isExpanded {
                node.loadChildrenIfNeeded()
            }
        }
        .onHover { isHovered = $0 }
        .onTapGesture {
            if node.isExpandable {
                activateDirectory()
            } else {
                handleFileTap()
            }
        }
        .onDrag {
            model.select(node)
            return FileTreeDragItemProvider.make(for: node.url)
        } preview: {
            FileTreeDragPreview(
                url: node.url,
                name: node.name,
                isDirectory: node.isExpandable
            )
        }
        .contextMenu {
            FileTreeItemContextMenu(
                model: model,
                itemURL: node.url,
                isDirectory: node.isExpandable,
                projectRootURL: projectRootURL,
                openDirectoryInTerminal: openDirectoryInTerminal
            )
        }
        .help(node.url.path(percentEncoded: false))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(displayName)
        .accessibilityHint(node.isExpandable ? "" : String(localized: "Double-click to open"))
    }

    private func activateDirectory() {
        model.select(node)
        withAnimation(.easeOut(duration: 0.08)) {
            model.setExpanded(!isExpanded, for: chainNodes)
        }
        if !isExpanded {
            node.loadChildrenIfNeeded()
        }
    }

    private func handleFileTap() {
        if model.handleFileTap(id: node.id) {
            model.openFile(url: node.url)
        }
    }
}

private struct FileTreeSearchRow: View {
    @ObservedObject var model: FileTreeSidebarModel
    let result: FileTreeSearchResult
    let gitState: FileTreeGitState
    let palette: WincGitPalette
    let openDirectoryInTerminal: (URL, FileTreeTerminalAction) -> Void

    @State private var isHovered = false

    private var isSelected: Bool {
        model.selectedNodeID == result.id
    }

    var body: some View {
        let absPath = result.url.standardizedFileURL.path
        let gitFile = result.isDirectory ? nil : gitState.status(forAbsolutePath: absPath)
        let isIgnored = gitState.isIgnored(absolutePath: absPath)

        HStack(spacing: 6) {
            if result.isDirectory {
                Image(systemName: "folder")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.textMuted)
                    .frame(width: 16, height: 16)
            } else {
                WincFileTypeIcon(fileName: result.name, isDark: palette.isDark)
                    .opacity(isIgnored ? 0.5 : 1.0)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(result.name)
                    .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(
                        gitFile.map { palette.statusColor(for: $0.diffReviewStatus) }
                            ?? (isIgnored ? palette.textDim : palette.text)
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let parentPath = result.parentPath {
                    Text(parentPath)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(palette.textDim)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 6)

            if let gitFile {
                Text(gitFile.wincStatusLetter)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.statusColor(for: gitFile.diffReviewStatus))
                    .frame(width: 13, alignment: .center)
            }
        }
        .contentShape(Rectangle())
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? palette.selectedBg : (isHovered ? palette.hoverBg : Color.clear))
        )
        .onHover { isHovered = $0 }
        .onTapGesture {
            if result.isDirectory {
                model.selectPath(result.id)
            } else if model.handleFileTap(id: result.id) {
                model.openFile(url: result.url)
            }
        }
        .onDrag {
            model.selectPath(result.id)
            return FileTreeDragItemProvider.make(for: result.url)
        } preview: {
            FileTreeDragPreview(
                url: result.url,
                name: result.name,
                isDirectory: result.isDirectory
            )
        }
        .contextMenu {
            FileTreeItemContextMenu(
                model: model,
                itemURL: result.url,
                isDirectory: result.isDirectory,
                projectRootURL: result.projectRootURL,
                openDirectoryInTerminal: openDirectoryInTerminal
            )
        }
        .help(result.path)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(result.name)
        .accessibilityHint(result.isDirectory ? "" : String(localized: "Double-click to open"))
    }
}

/// Tracks consecutive taps on file tree rows so single-click selects immediately
/// without waiting for a double-click disambiguation timeout.
struct FileTreeTapDetector {
    private var lastTap: (id: String, at: Date)?

    mutating func registerTap(
        id: String,
        at now: Date = Date(),
        doubleClickInterval: TimeInterval = NSEvent.doubleClickInterval
    ) -> Bool {
        if let last = lastTap,
           last.id == id,
           now.timeIntervalSince(last.at) <= doubleClickInterval {
            lastTap = nil
            return true
        }
        lastTap = (id, now)
        return false
    }

    mutating func reset() {
        lastTap = nil
    }
}

/// Produces plain-text shell-escaped absolute path drag payloads so dragging
/// from the sidebar onto a terminal surface inserts the original file path.
///
/// Avoid `NSURL` / `public.file-url` payloads with SwiftUI's `.onDrag`: on
/// macOS, SwiftUI stages `public.file-url` item providers into a temporary
/// `~/Library/Caches/com.apple.SwiftUI.Drag-<UUID>/` directory, which copies
/// the file and drops the temporary cache path instead of the original path.
enum FileTreeDragItemProvider {
    static func escapedPath(for url: URL) -> String {
        Ghostty.Shell.escape(url.standardizedFileURL.path)
    }

    static func make(for url: URL) -> NSItemProvider {
        NSItemProvider(object: escapedPath(for: url) as NSString)
    }
}

struct FileTreeDragPreview: View {
    let url: URL
    let name: String
    let isDirectory: Bool

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 6) {
            if isDirectory {
                Image(systemName: "folder")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
            } else {
                WincFileTypeIcon(fileName: name, isDark: colorScheme == .dark)
            }

            Text(name)
                .font(.system(size: 12))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

enum FileTreeItemOperations {
    static func creationDirectory(for itemURL: URL, isDirectory: Bool) -> URL {
        let standardized = itemURL.standardizedFileURL
        return isDirectory ? standardized : standardized.deletingLastPathComponent()
    }

    static func destinationURL(name: String, in parent: URL) throws -> URL {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }

        let destination = parent.appendingPathComponent(trimmed)
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw CocoaError(.fileWriteFileExists)
        }
        return destination
    }

    @MainActor
    static func createFile(named name: String, in directory: URL, model: FileTreeSidebarModel) {
        if let endpoint = model.remoteEndpoint {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", !trimmed.contains("/") else {
                FileTreeOperationAlert.show(error: CocoaError(.fileWriteInvalidFileName))
                return
            }
            let targetPath = directory.appendingPathComponent(trimmed).path(percentEncoded: false)
            Task { @MainActor in
                let result = await Task.detached(priority: .userInitiated) {
                    RemoteWorkspaceFS.createFile(path: targetPath, endpoint: endpoint)
                }.value
                switch result {
                case .success: model.refresh(directory: directory)
                case .failure(let error): FileTreeOperationAlert.show(error: error)
                }
            }
            return
        }
        performFileOperation(refreshing: directory, model: model) {
            let url = try destinationURL(name: name, in: directory)
            guard FileManager.default.createFile(atPath: url.path, contents: Data()) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }

    @MainActor
    static func createFolder(named name: String, in directory: URL, model: FileTreeSidebarModel) {
        if let endpoint = model.remoteEndpoint {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", !trimmed.contains("/") else {
                FileTreeOperationAlert.show(error: CocoaError(.fileWriteInvalidFileName))
                return
            }
            let targetPath = directory.appendingPathComponent(trimmed).path(percentEncoded: false)
            Task { @MainActor in
                let result = await Task.detached(priority: .userInitiated) {
                    RemoteWorkspaceFS.createDirectory(path: targetPath, endpoint: endpoint)
                }.value
                switch result {
                case .success: model.refresh(directory: directory)
                case .failure(let error): FileTreeOperationAlert.show(error: error)
                }
            }
            return
        }
        performFileOperation(refreshing: directory, model: model) {
            let url = try destinationURL(name: name, in: directory)
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: false
            )
        }
    }

    @MainActor
    static func renameItem(at itemURL: URL, to name: String, model: FileTreeSidebarModel) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != itemURL.lastPathComponent else { return }
        let parent = itemURL.deletingLastPathComponent()
        if let endpoint = model.remoteEndpoint {
            guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", !trimmed.contains("/") else {
                FileTreeOperationAlert.show(error: CocoaError(.fileWriteInvalidFileName))
                return
            }
            let oldPath = itemURL.path(percentEncoded: false)
            let newPath = parent.appendingPathComponent(trimmed).path(percentEncoded: false)
            Task { @MainActor in
                let result = await Task.detached(priority: .userInitiated) {
                    RemoteWorkspaceFS.renameItem(from: oldPath, to: newPath, endpoint: endpoint)
                }.value
                switch result {
                case .success: model.refresh(directory: parent)
                case .failure(let error): FileTreeOperationAlert.show(error: error)
                }
            }
            return
        }
        performFileOperation(refreshing: parent, model: model) {
            let destination = try destinationURL(name: trimmed, in: parent)
            try FileManager.default.moveItem(at: itemURL, to: destination)
        }
    }

    @MainActor
    static func moveToTrash(itemURL: URL, model: FileTreeSidebarModel) {
        let parent = itemURL.deletingLastPathComponent()
        if let endpoint = model.remoteEndpoint {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Delete Remote Item Permanently?")
            alert.informativeText = String(
                localized: "“\(itemURL.lastPathComponent)” will be permanently deleted on \(endpoint.formattedHostLabel). This cannot be undone."
            )
            alert.addButton(withTitle: String(localized: "Delete"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let targetPath = itemURL.path(percentEncoded: false)
            Task { @MainActor in
                let result = await Task.detached(priority: .userInitiated) {
                    RemoteWorkspaceFS.removeItem(path: targetPath, endpoint: endpoint)
                }.value
                switch result {
                case .success: model.refresh(directory: parent)
                case .failure(let error): FileTreeOperationAlert.show(error: error)
                }
            }
            return
        }
        performFileOperation(refreshing: parent, model: model) {
            try FileManager.default.trashItem(at: itemURL, resultingItemURL: nil)
        }
    }

    @MainActor
    static func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    @MainActor
    private static func performFileOperation(
        refreshing directory: URL,
        model: FileTreeSidebarModel,
        operation: () throws -> Void
    ) {
        do {
            try operation()
            model.refresh(directory: directory)
        } catch {
            FileTreeOperationAlert.show(error: error)
        }
    }
}

private struct FileTreeItemContextMenu: View {
    @ObservedObject var model: FileTreeSidebarModel
    let itemURL: URL
    let isDirectory: Bool
    var projectRootURL: URL?
    let openDirectoryInTerminal: (URL, FileTreeTerminalAction) -> Void

    private var creationDirectory: URL {
        FileTreeItemOperations.creationDirectory(for: itemURL, isDirectory: isDirectory)
    }

    var body: some View {
        if isDirectory {
            Button("Open in New Tab") {
                openDirectoryInTerminal(itemURL, .newTab)
            }
            Button("Open in New Window") {
                openDirectoryInTerminal(itemURL, .newWindow)
            }

            Divider()

            Button("Split Right") {
                openDirectoryInTerminal(itemURL, .splitRight)
            }
            Button("Split Down") {
                openDirectoryInTerminal(itemURL, .splitDown)
            }
            Button("Split Left") {
                openDirectoryInTerminal(itemURL, .splitLeft)
            }
            Button("Split Up") {
                openDirectoryInTerminal(itemURL, .splitUp)
            }
        } else {
            Button("Open") {
                model.openFile(url: itemURL)
            }
            if model.remoteEndpoint == nil {
                Button("Open with System App") {
                    FilePreviewController.systemOpen(itemURL, kind: .auto)
                }
            }
        }

        Divider()

        Button("New File...") {
            FileTreeOperationAlert.prompt(
                title: String(localized: "New File..."),
                actionTitle: String(localized: "Create"),
                initialValue: ""
            ) { name in
                FileTreeItemOperations.createFile(named: name, in: creationDirectory, model: model)
            }
        }
        Button("New Folder...") {
            FileTreeOperationAlert.prompt(
                title: String(localized: "New Folder..."),
                actionTitle: String(localized: "Create"),
                initialValue: ""
            ) { name in
                FileTreeItemOperations.createFolder(named: name, in: creationDirectory, model: model)
            }
        }
        Button("Rename...") {
            FileTreeOperationAlert.prompt(
                title: String(localized: "Rename..."),
                actionTitle: String(localized: "Rename"),
                initialValue: itemURL.lastPathComponent
            ) { name in
                FileTreeItemOperations.renameItem(at: itemURL, to: name, model: model)
            }
        }
        Button(
            model.remoteEndpoint == nil ? String(localized: "Move to Trash") : String(localized: "Delete Permanently"),
            role: .destructive
        ) {
            FileTreeItemOperations.moveToTrash(itemURL: itemURL, model: model)
        }

        Divider()

        Button(model.remoteEndpoint == nil ? String(localized: "Copy Path") : String(localized: "Copy Remote Path")) {
            FileTreeItemOperations.copy(itemURL.path(percentEncoded: false))
        }
        Button("Copy Relative Path") {
            FileTreeItemOperations.copy(model.relativePath(for: itemURL, relativeTo: projectRootURL))
        }
        Button(String(localized: "Copy File Name")) {
            FileTreeItemOperations.copy(itemURL.lastPathComponent)
        }
        if model.remoteEndpoint == nil {
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([itemURL])
            }
        }

        Divider()

        Button("Refresh") {
            model.refreshAll()
        }
    }
}

private struct FileTreeRootContextMenu: View {
    @ObservedObject var model: FileTreeSidebarModel
    let rootURL: URL

    var body: some View {
        Button("New File...") {
            FileTreeOperationAlert.prompt(
                title: String(localized: "New File..."),
                actionTitle: String(localized: "Create"),
                initialValue: ""
            ) { name in
                FileTreeItemOperations.createFile(named: name, in: rootURL, model: model)
            }
        }
        Button("New Folder...") {
            FileTreeOperationAlert.prompt(
                title: String(localized: "New Folder..."),
                actionTitle: String(localized: "Create"),
                initialValue: ""
            ) { name in
                FileTreeItemOperations.createFolder(named: name, in: rootURL, model: model)
            }
        }

        Divider()

        Button(String(localized: "Copy Path")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(rootURL.path(percentEncoded: false), forType: .string)
        }
        if model.remoteEndpoint == nil {
            Button(String(localized: "Reveal in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([rootURL])
            }
        }

        Divider()

        Button("Refresh") {
            model.refreshAll()
        }
    }
}

@MainActor
private enum FileTreeOperationAlert {
    static func prompt(
        title: String,
        actionTitle: String,
        initialValue: String,
        action: @escaping (String) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: actionTitle)
        alert.addButton(withTitle: String(localized: "Cancel"))

        let field = NSTextField(string: initialValue)
        field.placeholderString = String(localized: "Name")
        field.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        alert.accessoryView = field

        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            action(field.stringValue)
        }

        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window, completionHandler: completion)
            DispatchQueue.main.async {
                alert.window.makeFirstResponder(field)
                field.selectText(nil)
            }
        } else {
            completion(alert.runModal())
        }
    }

    static func show(error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "File Operation Failed")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: String(localized: "OK"))

        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }
}

private struct FileTreeMessageView: View {
    let title: LocalizedStringKey
    let systemImage: String
    let message: String?
    var showsProgress: Bool = false

    var body: some View {
        VStack(spacing: 8) {
            Spacer()
            if showsProgress {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
            }
            Text(title)
                .font(.headline)
            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
final class FileTreeProjectGroup: ObservableObject, Identifiable {
    let id: String
    let project: WorkspaceProject
    let relativeDisplayPath: String
    var onMutation: (() -> Void)?

    @Published private(set) var children: [FileTreeNode] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var isLoading = false
    @Published private(set) var isTruncated = false

    private var didLoadChildren = false
    private var loadID = UUID()

    init(
        project: WorkspaceProject,
        relativeDisplayPath: String,
        onMutation: (() -> Void)? = nil
    ) {
        self.id = project.id
        self.project = project
        self.relativeDisplayPath = relativeDisplayPath
        self.onMutation = onMutation
    }

    func invalidateChildren() {
        guard didLoadChildren else { return }
        loadID = UUID()
        didLoadChildren = false
        isLoading = false
        isTruncated = false
        for child in children { child.invalidateChildren() }
        onMutation?()
    }

    func loadChildrenIfNeeded() {
        guard !didLoadChildren else { return }
        didLoadChildren = true
        loadChildren()
    }

    func refreshChildren() {
        didLoadChildren = true
        loadChildren()
    }

    func nodes(withURL targetURL: URL) -> [FileTreeNode] {
        var matches: [FileTreeNode] = []
        for child in children {
            child.collectNodes(withURL: targetURL, into: &matches)
        }
        return matches
    }

    func node(withID id: FileTreeNode.ID) -> FileTreeNode? {
        for child in children {
            if let match = child.node(withID: id) { return match }
        }
        return nil
    }

    private func loadChildren() {
        isLoading = children.isEmpty
        loadID = UUID()
        let loadID = loadID
        let url = project.url
        let scopeID = id
        onMutation?()
        Task.detached(priority: .userInitiated) { [weak self] in
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(
                atPath: url.path(percentEncoded: false),
                isDirectory: &isDir
            ) && isDir.boolValue

            guard exists else {
                await MainActor.run { [weak self] in
                    guard let self, self.loadID == loadID else { return }
                    self.isLoading = false
                    self.children = []
                    self.isTruncated = false
                    self.errorMessage = String(localized: "Directory not found")
                    self.onMutation?()
                }
                return
            }

            let result = Result { try FileTreeEntry.readDirectoryBounded(url) }
            await MainActor.run { [weak self] in
                guard let self, self.loadID == loadID else { return }
                self.isLoading = false
                switch result {
                case .success(let listing):
                    self.children = FileTreeNode.reconcile(
                        listing.entries,
                        with: self.children,
                        scopeID: scopeID,
                        onMutation: self.onMutation
                    )
                    self.isTruncated = listing.isTruncated
                    self.errorMessage = nil
                case .failure(let error):
                    self.children = []
                    self.isTruncated = false
                    self.errorMessage = error.localizedDescription
                }
                self.onMutation?()
            }
        }
    }
}

@MainActor
final class FileTreeSidebarModel: ObservableObject {
    @Published private(set) var children: [FileTreeNode] = []
    @Published private(set) var isRootTruncated = false
    @Published private(set) var treeRevision: Int = 0
    @Published private(set) var isMultiProject = false
    @Published private(set) var projectGroups: [FileTreeProjectGroup] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var selectedNodeID: FileTreeNode.ID?
    @Published private(set) var isLoading = false
    @Published private var expandedNodeIDs: Set<FileTreeNode.ID> = []
    @Published private var collapsedProjectGroupIDs: Set<String> = []
    @Published var searchQuery = "" {
        didSet {
            guard searchQuery != oldValue else { return }
            scheduleSearch()
        }
    }
    @Published var searchOptions = AgentSessionSearchOptions() {
        didSet {
            guard searchOptions != oldValue else { return }
            scheduleSearch()
        }
    }
    @Published fileprivate private(set) var searchResults: [FileTreeSearchResult] = []
    @Published private(set) var isSearching = false
    @Published private(set) var searchError: String?
    @Published private(set) var remoteEndpoint: RemoteWorkspaceEndpoint?

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.adeck.app",
        category: "FileTreeSidebarModel"
    )

    typealias RemotePathResolver = @Sendable (String, RemoteWorkspaceEndpoint) -> String?
    typealias RemoteDirectoryReader = @Sendable (String, RemoteWorkspaceEndpoint) -> (entries: [RemoteWorkspaceEntry], isTruncated: Bool)?
    typealias RemoteControlSocketChecker = @Sendable (RemoteWorkspaceEndpoint) -> Bool

    private var rootURL: URL?
    private var rootStates: [String: RootState] = [:]
    private var rootLoadID = UUID()
    private var configLoadID = UUID()
    private var searchTask: Task<Void, Never>?
    private var remotePollTask: Task<Void, Never>?
    private var remoteObservers: [NSObjectProtocol] = []
    private var searchNeedsRefresh = false
    private var watcher: FileTreeDirectoryWatcher?
    private var configWatcher: WorkspaceSubProjectsWatcher?
    private var watchedRootPaths: [String] = []
    private var refreshTask: Task<Void, Never>?
    private var pendingDirectories = Set<String>()
    private var needsFullRefresh = false
    private var tapDetector = FileTreeTapDetector()
    private var activeOwners: Set<String> = []
    private var isRemoteRootLoadInFlight = false
    private var hasResolvedRemoteRootPath = false
    private let remotePathResolver: RemotePathResolver?
    private let remoteDirectoryReader: RemoteDirectoryReader?
    private let remoteControlSocketChecker: RemoteControlSocketChecker?
    private(set) var isActive = false

    init(
        remotePathResolver: RemotePathResolver? = nil,
        remoteDirectoryReader: RemoteDirectoryReader? = nil,
        remoteControlSocketChecker: RemoteControlSocketChecker? = nil
    ) {
        self.remotePathResolver = remotePathResolver
        self.remoteDirectoryReader = remoteDirectoryReader
        self.remoteControlSocketChecker = remoteControlSocketChecker
    }

    var currentRootURL: URL? { rootURL }

    private func hasLiveRemoteTransport(for endpoint: RemoteWorkspaceEndpoint) -> Bool {
        if let remoteControlSocketChecker {
            return remoteControlSocketChecker(endpoint)
        }
        return endpoint.hasLiveControlSocket
    }

    func setActive(_ active: Bool) {
        setActive(active, owner: "default")
    }

    func setActive(_ active: Bool, owner: String) {
        if active {
            activeOwners.insert(owner)
        } else {
            activeOwners.remove(owner)
        }
        let nextActive = !activeOwners.isEmpty
        guard nextActive != isActive else { return }
        isActive = nextActive
        stopWatching()
        if nextActive {
            startWatching()
            if let endpoint = remoteEndpoint {
                // Never run local workspace configuration or FileManager scans for
                // remote SSH paths; refresh remotely instead (skipping if an initial
                // remote load is already in flight).
                if !isRemoteRootLoadInFlight {
                    if hasLiveRemoteTransport(for: endpoint) {
                        if children.isEmpty {
                            isLoading = true
                            errorMessage = nil
                        }
                        refreshRemoteVisibleDirectories(
                            preserveExistingOnFailure: !children.isEmpty,
                            force: true
                        )
                    } else if children.isEmpty {
                        errorMessage = String(
                            localized: "Remote file tree requires SSH multiplexing. Connect via the built-in ssh shell integration."
                        )
                        notifyTreeChanged()
                    }
                }
            } else {
                reloadWorkspaceConfiguration(forceRefresh: true)
            }
            scheduleSearch()
        } else {
            searchTask?.cancel()
            searchTask = nil
        }
    }

    /// Updates the SSH transport socket when another tab shares the same remote
    /// `(hostKey, port, remotePath)` without discarding the loaded file tree.
    func refreshRemoteEndpointIfNeeded(_ endpoint: RemoteWorkspaceEndpoint) {
        guard let current = remoteEndpoint else {
            setTarget(.remote(endpoint))
            return
        }
        let sameProject = current.hostKey == endpoint.hostKey
            && current.port == endpoint.port
            && WorkspaceTargetResolver.normalizeRemotePath(current.remotePath)
                == WorkspaceTargetResolver.normalizeRemotePath(endpoint.remotePath)
        guard sameProject else {
            setTarget(.remote(endpoint))
            return
        }

        let currentLive = hasLiveRemoteTransport(for: current)
        let incomingLive = hasLiveRemoteTransport(for: endpoint)
        if current == endpoint {
            // `hasLiveControlSocket` is computed from live transport state and is
            // not part of `Equatable`; retry once transport becomes ready.
            if incomingLive && isActive && !isRemoteRootLoadInFlight && (children.isEmpty || errorMessage != nil) {
                startWatching()
                isLoading = children.isEmpty
                errorMessage = nil
                refreshRemoteVisibleDirectories(
                    preserveExistingOnFailure: !children.isEmpty,
                    force: true
                )
            }
            return
        }

        if !currentLive || incomingLive {
            let preservedPath = hasResolvedRemoteRootPath ? current.remotePath : endpoint.remotePath
            let updatedEndpoint = endpoint.withPath(preservedPath)
            remoteEndpoint = updatedEndpoint
            propagateRemoteEndpoint(updatedEndpoint, in: children)
            if isActive && incomingLive && !isRemoteRootLoadInFlight && (children.isEmpty || errorMessage != nil) {
                startWatching()
                isLoading = children.isEmpty
                errorMessage = nil
                refreshRemoteVisibleDirectories(
                    preserveExistingOnFailure: !children.isEmpty,
                    force: true
                )
            }
        }
    }

    private func propagateRemoteEndpoint(_ endpoint: RemoteWorkspaceEndpoint, in nodes: [FileTreeNode]) {
        for node in nodes {
            node.updateRemoteEndpoint(endpoint)
        }
    }

    private func startWatching() {
        guard isActive else { return }
        if remoteEndpoint != nil {
            startRemotePolling()
            return
        }
        guard let rootURL else { return }
        installConfigWatcher(for: rootURL)
        installDirectoryWatcher(for: rootURL)
    }

    private func startRemotePolling() {
        remotePollTask?.cancel()
        for obs in remoteObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        remoteObservers = []
        guard remoteEndpoint != nil else { return }
        let center = NotificationCenter.default
        let channelObs = center.addObserver(
            forName: RemoteSSHChannelBroker.channelStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let sid = note.userInfo?["surfaceId"] as? String
            let connected = (note.userInfo?["connected"] as? Bool) ?? false
            guard connected else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isActive, let endpoint = self.remoteEndpoint else { return }
                if let sid, sid != endpoint.surfaceId { return }
                if self.children.isEmpty {
                    self.isLoading = true
                    self.errorMessage = nil
                }
                self.refreshRemoteVisibleDirectories(
                    preserveExistingOnFailure: !self.children.isEmpty,
                    force: true
                )
            }
        }
        let stabilizeObs = center.addObserver(
            forName: RemoteSSHNetworkGuard.networkDidStabilizeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive, self.remoteEndpoint != nil, NSApp.isActive else { return }
                self.refreshRemoteVisibleDirectories(preserveExistingOnFailure: true, force: false)
            }
        }
        let activeObs = center.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive, self.remoteEndpoint != nil,
                      !RemoteSSHNetworkGuard.shared.shouldPauseRemotePolling else { return }
                self.refreshRemoteVisibleDirectories(preserveExistingOnFailure: true, force: false)
            }
        }
        remoteObservers = [channelObs, stabilizeObs, activeObs]
        remotePollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let self, self.isActive, self.remoteEndpoint != nil else { break }
                if RemoteSSHNetworkGuard.shared.shouldPauseRemotePolling || !NSApp.isActive {
                    continue
                }
                self.refreshRemoteVisibleDirectories(preserveExistingOnFailure: true, force: false)
            }
        }
    }

    private func installConfigWatcher(for rootURL: URL) {
        guard isActive, remoteEndpoint == nil else { return }
        configWatcher?.stop()
        configWatcher = WorkspaceSubProjectsWatcher(rootURL: rootURL) { [weak self] in
            guard let self, self.isActive, self.remoteEndpoint == nil, self.rootURL == rootURL else { return }
            self.reloadWorkspaceConfiguration(forceRefresh: false)
        }
    }

    private func installDirectoryWatcher(for rootURL: URL) {
        guard isActive, remoteEndpoint == nil else { return }
        var urls: [URL] = [rootURL]
        if isMultiProject {
            for group in projectGroups where group.project.exists {
                urls.append(group.project.url)
            }
        }
        var seen = Set<String>()
        let normalizedPaths = urls
            .map { $0.resolvingSymlinksInPath().path }
            .filter { seen.insert($0).inserted }
            .sorted()

        guard normalizedPaths != watchedRootPaths || watcher == nil else { return }
        watcher?.stop()
        watchedRootPaths = normalizedPaths
        watcher = FileTreeDirectoryWatcher(rootURLs: urls) { [weak self] paths, rescan in
            guard let self, self.isActive, self.rootURL == rootURL else { return }
            self.pendingDirectories.formUnion(paths)
            self.needsFullRefresh = self.needsFullRefresh || rescan
            guard self.refreshTask == nil else { return }
            self.refreshTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard let self, self.isActive, self.rootURL == rootURL else { return }
                self.refreshTask = nil
                let changed = self.pendingDirectories
                let refreshAll = self.needsFullRefresh
                self.pendingDirectories.removeAll()
                self.needsFullRefresh = false
                self.refreshVisibleDirectories(changed: refreshAll ? nil : changed)
                self.scheduleSearch(preservingResults: true)
            }
        }
    }

    private func stopWatching() {
        watcher?.stop()
        watcher = nil
        configWatcher?.stop()
        configWatcher = nil
        watchedRootPaths = []
        refreshTask?.cancel()
        refreshTask = nil
        remotePollTask?.cancel()
        remotePollTask = nil
        for obs in remoteObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        remoteObservers = []
        pendingDirectories.removeAll()
        needsFullRefresh = false
    }

    private func refreshVisibleDirectories(changed: Set<String>? = nil) {
        if remoteEndpoint != nil {
            refreshRemoteVisibleDirectories(
                preserveExistingOnFailure: !children.isEmpty,
                force: false
            )
            return
        }
        guard let rootURL else { return }
        FileTreeSearch.invalidateCache(forRootPath: rootURL.path(percentEncoded: false))
        for group in projectGroups {
            FileTreeSearch.invalidateCache(forRootPath: group.project.path)
        }
        func affected(_ url: URL) -> Bool {
            guard let changed else { return true }
            return changed.contains(url.resolvingSymlinksInPath().path)
        }
        func refresh(_ nodes: [FileTreeNode]) {
            for node in nodes where node.isExpandable {
                guard expandedNodeIDs.contains(node.id) else {
                    node.invalidateChildren()
                    continue
                }
                if affected(node.url) { node.refreshChildren() }
                refresh(node.children)
            }
        }

        if isMultiProject {
            for group in projectGroups {
                guard isProjectGroupExpanded(group) else {
                    if affected(group.project.url) {
                        group.invalidateChildren()
                    }
                    continue
                }
                if affected(group.project.url) {
                    group.refreshChildren()
                }
                refresh(group.children)
            }
            return
        }

        if affected(rootURL) {
            rootLoadID = UUID()
            loadRootChildren(rootURL, loadID: rootLoadID)
        }
        refresh(children)
    }

    private struct RootState {
        var children: [FileTreeNode]
        var isMultiProject: Bool
        var projectGroups: [FileTreeProjectGroup]
        var errorMessage: String?
        var selectedNodeID: FileTreeNode.ID?
        var expandedNodeIDs: Set<FileTreeNode.ID>
        var collapsedProjectGroupIDs: Set<String>
    }

    var hasSearchQuery: Bool {
        !trimmedSearchQuery.isEmpty
    }

    deinit {
        searchTask?.cancel()
        refreshTask?.cancel()
        remotePollTask?.cancel()
        for obs in remoteObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        let watcher = watcher
        let configWatcher = configWatcher
        Task { @MainActor in
            watcher?.stop()
            configWatcher?.stop()
        }
    }

    func setTarget(_ target: WorkspaceTarget?) {
        switch target {
        case .remote(let endpoint):
            setRemoteEndpoint(endpoint)
        case .local(let url):
            if remoteEndpoint != nil {
                remoteEndpoint = nil
                isRemoteRootLoadInFlight = false
                hasResolvedRemoteRootPath = false
                rootURL = nil
            }
            setRoot(url)
        case nil:
            if remoteEndpoint != nil {
                remoteEndpoint = nil
                isRemoteRootLoadInFlight = false
                hasResolvedRemoteRootPath = false
                rootURL = nil
            }
            setRoot(nil)
        }
    }

    private func setRemoteEndpoint(_ endpoint: RemoteWorkspaceEndpoint) {
        if remoteEndpoint == endpoint, rootURL != nil {
            if hasLiveRemoteTransport(for: endpoint) && !isRemoteRootLoadInFlight && (children.isEmpty || errorMessage != nil) {
                isLoading = children.isEmpty
                errorMessage = nil
                startWatching()
                refreshRemoteVisibleDirectories(
                    preserveExistingOnFailure: !children.isEmpty,
                    force: true
                )
            }
            return
        }
        stopWatching()
        remoteEndpoint = endpoint
        isRemoteRootLoadInFlight = false
        hasResolvedRemoteRootPath = false
        rootLoadID = UUID()
        configLoadID = UUID()
        searchTask?.cancel()
        searchTask = nil
        searchResults = []
        isSearching = false
        searchError = nil
        isMultiProject = false
        projectGroups = []

        guard hasLiveRemoteTransport(for: endpoint) else {
            rootURL = URL(fileURLWithPath: endpoint.remotePath, isDirectory: true)
            children = []
            isLoading = false
            isRootTruncated = false
            errorMessage = String(
                localized: "Remote file tree requires SSH multiplexing. Connect via the built-in ssh shell integration."
            )
            // Keep remote observers armed when active so channel connect wakes the tree immediately.
            startWatching()
            notifyTreeChanged()
            return
        }

        rootURL = URL(fileURLWithPath: endpoint.remotePath, isDirectory: true)
        children = []
        selectedNodeID = nil
        expandedNodeIDs = []
        errorMessage = nil
        isLoading = true
        startWatching()
        loadRemoteWorkspace(endpoint, loadID: rootLoadID, preserveExistingOnFailure: false)
        scheduleSearch()
    }

    private func loadRemoteWorkspace(
        _ endpoint: RemoteWorkspaceEndpoint,
        loadID: UUID,
        preserveExistingOnFailure: Bool = false
    ) {
        isRemoteRootLoadInFlight = true
        let needsPathResolution = !hasResolvedRemoteRootPath || !endpoint.remotePath.hasPrefix("/")
        let pathResolver = remotePathResolver
        let dirReader = remoteDirectoryReader
        Task.detached(priority: .userInitiated) { [weak self] in
            let resolvedPath: String
            if needsPathResolution {
                if let pathResolver {
                    resolvedPath = pathResolver(endpoint.remotePath, endpoint) ?? endpoint.remotePath
                } else {
                    resolvedPath = RemoteWorkspaceFS.resolveAbsolutePath(endpoint.remotePath, endpoint: endpoint)
                        ?? endpoint.remotePath
                }
            } else {
                resolvedPath = endpoint.remotePath
            }
            let resolvedEndpoint = endpoint.withPath(resolvedPath)
            let listing: (entries: [RemoteWorkspaceEntry], isTruncated: Bool)?
            if let dirReader {
                listing = dirReader(resolvedPath, resolvedEndpoint)
            } else {
                listing = RemoteWorkspaceFS.readDirectoryBounded(path: resolvedPath, endpoint: resolvedEndpoint)
            }
            await MainActor.run { [weak self] in
                guard let self, self.rootLoadID == loadID, self.remoteEndpoint != nil else { return }
                self.isRemoteRootLoadInFlight = false
                self.isLoading = false
                // Preserve any newer live transport fields applied while this load was in flight.
                let activeEndpoint = (self.remoteEndpoint ?? resolvedEndpoint).withPath(resolvedPath)
                if let listing {
                    self.hasResolvedRemoteRootPath = resolvedPath.hasPrefix("/")
                    self.remoteEndpoint = activeEndpoint
                    self.rootURL = URL(fileURLWithPath: resolvedPath, isDirectory: true)
                    let entries = listing.entries.map {
                        FileTreeEntry(
                            url: URL(fileURLWithPath: $0.fullPath, isDirectory: $0.isDirectory),
                            isExpandable: $0.isDirectory && !$0.isSymlink,
                            isSymlink: $0.isSymlink,
                            remoteEndpoint: activeEndpoint
                        )
                    }
                    self.children = FileTreeNode.reconcile(
                        entries,
                        with: self.children,
                        remoteDirectoryReader: self.remoteDirectoryReader,
                        onMutation: { [weak self] in self?.notifyTreeChanged() }
                    )
                    self.isRootTruncated = listing.isTruncated
                    self.errorMessage = nil
                } else if preserveExistingOnFailure && !self.children.isEmpty {
                    Self.logger.warning("Transient remote file tree refresh failure on \(endpoint.formattedHostLabel, privacy: .public); preserving existing tree")
                } else {
                    self.remoteEndpoint = activeEndpoint
                    self.rootURL = URL(fileURLWithPath: resolvedPath, isDirectory: true)
                    self.children = []
                    self.isRootTruncated = false
                    self.errorMessage = String(localized: "Unable to read remote directory on \(endpoint.formattedHostLabel).")
                }
                self.notifyTreeChanged()
            }
        }
    }

    private func refreshRemoteVisibleDirectories(
        preserveExistingOnFailure: Bool = true,
        force: Bool = false
    ) {
        guard let endpoint = remoteEndpoint else { return }
        guard hasLiveRemoteTransport(for: endpoint) else {
            if children.isEmpty {
                isLoading = false
                errorMessage = String(
                    localized: "Remote file tree requires SSH multiplexing. Connect via the built-in ssh shell integration."
                )
                notifyTreeChanged()
            }
            return
        }
        if !force && isRemoteRootLoadInFlight {
            return
        }
        if children.isEmpty {
            isLoading = true
            errorMessage = nil
        }
        rootLoadID = UUID()
        loadRemoteWorkspace(
            endpoint,
            loadID: rootLoadID,
            preserveExistingOnFailure: preserveExistingOnFailure
        )
        propagateRemoteEndpoint(endpoint, in: children)
        func refreshExpanded(_ nodes: [FileTreeNode]) {
            for node in nodes where node.isExpandable && expandedNodeIDs.contains(node.id) {
                node.refreshChildren(preserveExistingOnFailure: preserveExistingOnFailure)
                refreshExpanded(node.children)
            }
        }
        refreshExpanded(children)
    }

    func openFile(url: URL) {
        let hostWindow = NSApp.keyWindow ?? NSApp.mainWindow
        guard let endpoint = remoteEndpoint else {
            FilePreviewController.shared.present(
                url: url,
                over: hostWindow,
                fallbackToSystemOpen: true
            )
            return
        }
        let remotePath = url.path(percentEncoded: false)
        Task { @MainActor in
            let result = await RemoteFileCache.shared.materialize(remotePath: remotePath, endpoint: endpoint)
            switch result {
            case .success(let materialized):
                FilePreviewController.shared.present(
                    url: materialized.url,
                    over: hostWindow,
                    fallbackToSystemOpen: false
                )
            case .failure(let error):
                FileTreeOperationAlert.show(error: error)
            }
        }
    }

    func setRoot(_ url: URL?) {
        let nextRoot = normalizedDirectoryURL(url)
            ?? FileManager.default.homeDirectoryForCurrentUser

        guard rootURL != nextRoot else { return }

        saveCurrentRootState()
        stopWatching()
        rootLoadID = UUID()
        configLoadID = UUID()
        searchTask?.cancel()
        searchTask = nil
        searchResults = []
        isSearching = false
        searchError = nil

        rootURL = nextRoot
        let nextKey = rootKey(nextRoot)

        if let state = rootStates[nextKey] {
            children = state.children
            isMultiProject = state.isMultiProject
            projectGroups = state.projectGroups
            errorMessage = state.errorMessage
            selectedNodeID = state.selectedNodeID
            expandedNodeIDs = state.expandedNodeIDs
            collapsedProjectGroupIDs = state.collapsedProjectGroupIDs
            isLoading = false
            startWatching()
            if isActive {
                reloadWorkspaceConfiguration(forceRefresh: true)
            }
            scheduleSearch()
            return
        }

        errorMessage = nil
        selectedNodeID = nil
        expandedNodeIDs = []
        collapsedProjectGroupIDs = []
        children = []
        isMultiProject = false
        projectGroups = []
        isLoading = true

        startWatching()
        rootLoadID = UUID()
        loadWorkspace(nextRoot, loadID: rootLoadID)
        scheduleSearch()
    }

    func select(_ node: FileTreeNode) {
        selectedNodeID = node.id
        tapDetector.reset()
    }

    func selectPath(_ path: String) {
        selectedNodeID = path
        tapDetector.reset()
    }

    func handleFileTap(id: FileTreeNode.ID) -> Bool {
        selectedNodeID = id
        return tapDetector.registerTap(id: id)
    }

    func clearSelection() {
        selectedNodeID = nil
        tapDetector.reset()
    }

    func relativePath(for url: URL, relativeTo baseURL: URL? = nil) -> String {
        guard let base = baseURL ?? rootURL else { return url.lastPathComponent }
        let rootPath = base.standardizedFileURL.path(percentEncoded: false)
        let path = url.standardizedFileURL.path(percentEncoded: false)
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard path.hasPrefix(prefix) else { return url.lastPathComponent }
        return String(path.dropFirst(prefix.count))
    }

    func refreshAll() {
        if remoteEndpoint != nil {
            refreshRemoteVisibleDirectories(
                preserveExistingOnFailure: !children.isEmpty,
                force: true
            )
            scheduleSearch(preservingResults: true)
            return
        }
        reloadWorkspaceConfiguration(forceRefresh: true)
        scheduleSearch(preservingResults: true)
    }

    func refresh(directory: URL) {
        FileTreeSearch.invalidateCache()
        selectedNodeID = nil
        tapDetector.reset()
        let standardized = directory.standardizedFileURL

        if isMultiProject {
            let targetPath = WorkspaceProject.trimmedPath(for: standardized)
            for group in projectGroups {
                if group.project.path == targetPath {
                    group.refreshChildren()
                }
                for match in group.nodes(withURL: standardized) {
                    match.refreshChildren()
                }
            }
            scheduleSearch()
            return
        }

        let matchesRoot = rootURL.map {
            WorkspaceProject.trimmedPath(for: standardized) == WorkspaceProject.trimmedPath(for: $0)
        } ?? false
        if matchesRoot {
            isLoading = children.isEmpty
            rootLoadID = UUID()
            if let endpoint = remoteEndpoint {
                loadRemoteWorkspace(
                    endpoint,
                    loadID: rootLoadID,
                    preserveExistingOnFailure: !children.isEmpty
                )
            } else {
                loadRootChildren(standardized, loadID: rootLoadID)
            }
        } else {
            if let endpoint = remoteEndpoint {
                propagateRemoteEndpoint(endpoint, in: children)
            }
            for match in nodes(withURL: standardized) {
                match.refreshChildren(preserveExistingOnFailure: remoteEndpoint != nil)
            }
        }

        scheduleSearch()
    }

    func isExpanded(_ node: FileTreeNode) -> Bool {
        expandedNodeIDs.contains(node.id)
    }

    func toggleExpanded(_ node: FileTreeNode) {
        if expandedNodeIDs.contains(node.id) {
            expandedNodeIDs.remove(node.id)
        } else {
            expandedNodeIDs.insert(node.id)
        }
        notifyTreeChanged()
    }

    func setExpanded(_ expanded: Bool, for nodes: [FileTreeNode]) {
        for node in nodes {
            if expanded {
                expandedNodeIDs.insert(node.id)
            } else {
                expandedNodeIDs.remove(node.id)
            }
        }
        notifyTreeChanged()
    }

    func collapseAll() {
        guard !expandedNodeIDs.isEmpty else { return }
        expandedNodeIDs.removeAll()
        notifyTreeChanged()
    }

    var selectedNode: FileTreeNode? {
        guard let selectedNodeID else { return nil }
        if isMultiProject {
            for group in projectGroups {
                if let match = group.node(withID: selectedNodeID) {
                    return match
                }
            }
            return nil
        }
        for child in children {
            if let match = child.node(withID: selectedNodeID) {
                return match
            }
        }
        return nil
    }

    private func notifyTreeChanged() {
        treeRevision &+= 1
    }

    func isProjectGroupExpanded(_ group: FileTreeProjectGroup) -> Bool {
        !collapsedProjectGroupIDs.contains(group.id)
    }

    func toggleProjectGroupExpanded(_ group: FileTreeProjectGroup) {
        if collapsedProjectGroupIDs.contains(group.id) {
            collapsedProjectGroupIDs.remove(group.id)
            group.loadChildrenIfNeeded()
        } else {
            collapsedProjectGroupIDs.insert(group.id)
        }
        notifyTreeChanged()
    }

    private func normalizedDirectoryURL(_ url: URL?) -> URL? {
        guard let url else { return nil }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: url.path(percentEncoded: false),
            isDirectory: &isDirectory
        ) else {
            return nil
        }

        if isDirectory.boolValue {
            return url.standardizedFileURL
        }

        return url.deletingLastPathComponent().standardizedFileURL
    }

    private func rootKey(_ url: URL) -> String {
        url.standardizedFileURL.path(percentEncoded: false)
    }

    private func saveCurrentRootState() {
        guard remoteEndpoint == nil else { return }
        guard let rootURL else { return }
        guard !isLoading else { return }
        rootStates[rootKey(rootURL)] = RootState(
            children: children,
            isMultiProject: isMultiProject,
            projectGroups: projectGroups,
            errorMessage: errorMessage,
            selectedNodeID: selectedNodeID,
            expandedNodeIDs: expandedNodeIDs,
            collapsedProjectGroupIDs: collapsedProjectGroupIDs
        )
    }

    private func nodes(withURL targetURL: URL) -> [FileTreeNode] {
        var matches: [FileTreeNode] = []
        for child in children {
            child.collectNodes(withURL: targetURL, into: &matches)
        }
        return matches
    }

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func searchTargets(for rootURL: URL) -> [FileTreeSearchTarget] {
        if isMultiProject {
            return projectGroups
                .filter(\.project.exists)
                .map { group in
                    FileTreeSearchTarget(
                        groupID: group.id,
                        projectName: group.project.name,
                        rootPath: group.project.path
                    )
                }
        }
        return [FileTreeSearchTarget(
            groupID: nil,
            projectName: nil,
            rootPath: rootURL.path(percentEncoded: false)
        )]
    }

    private func scheduleSearch(preservingResults: Bool = false) {
        if preservingResults, searchTask != nil {
            searchNeedsRefresh = true
            return
        }
        searchTask?.cancel()
        searchTask = nil
        searchNeedsRefresh = false
        guard isActive else { return }

        let query = trimmedSearchQuery
        guard !query.isEmpty else {
            searchResults = []
            isSearching = false
            searchError = nil
            return
        }

        do {
            _ = try AgentSessionSearchPattern(query: query, options: searchOptions)
            searchError = nil
        } catch {
            searchResults = []
            isSearching = false
            searchError = String(localized: "Invalid regular expression")
            return
        }

        guard let rootURL else {
            searchResults = []
            isSearching = false
            return
        }

        let rootPath = rootURL.path(percentEncoded: false)
        let targets = searchTargets(for: rootURL)
        let options = searchOptions
        let activeRemote = remoteEndpoint
        if !preservingResults { searchResults = [] }
        isSearching = !preservingResults || searchResults.isEmpty

        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }

            let worker = Task.detached(priority: .utility) { () -> [FileTreeSearchResult]? in
                if let activeRemote {
                    guard activeRemote.hasLiveControlSocket else { return [] }
                    let entries = RemoteWorkspaceFS.searchFiles(
                        rootPath: rootPath,
                        query: query,
                        endpoint: activeRemote
                    )
                    let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
                    return entries.map { entry in
                        let rel = entry.fullPath.hasPrefix(prefix)
                            ? String(entry.fullPath.dropFirst(prefix.count))
                            : entry.name
                        return FileTreeSearchResult(
                            id: entry.fullPath,
                            path: entry.fullPath,
                            name: entry.name,
                            relativePath: rel,
                            isDirectory: entry.isDirectory,
                            contentKind: .other,
                            projectGroupID: nil,
                            projectName: nil,
                            projectRootPath: rootPath
                        )
                    }
                }
                return await FileTreeSearch.find(
                    targets: targets,
                    query: query,
                    options: options
                )
            }
            let results = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard !Task.isCancelled,
                  let results,
                  let self,
                  self.trimmedSearchQuery == query,
                  self.searchOptions == options,
                  self.rootURL?.path(percentEncoded: false) == rootPath else { return }
            self.searchResults = results
            self.isSearching = false
            self.searchTask = nil
            if self.searchNeedsRefresh { self.scheduleSearch(preservingResults: true) }
        }
    }

    private func reloadWorkspaceConfiguration(forceRefresh: Bool) {
        guard remoteEndpoint == nil else {
            if forceRefresh {
                refreshRemoteVisibleDirectories(
                    preserveExistingOnFailure: !children.isEmpty,
                    force: false
                )
            }
            return
        }
        guard let rootURL else { return }
        configLoadID = UUID()
        let loadID = configLoadID
        Task.detached(priority: .userInitiated) { [weak self] in
            let config = WorkspaceProjectConfig.load(for: rootURL)
            await MainActor.run { [weak self] in
                guard let self, self.remoteEndpoint == nil, self.configLoadID == loadID, self.rootURL == rootURL else { return }
                let changed = self.applyWorkspaceConfig(config)
                if forceRefresh || changed {
                    self.refreshVisibleDirectories(changed: nil)
                    if changed {
                        self.scheduleSearch(preservingResults: false)
                    }
                }
            }
        }
    }

    @discardableResult
    private func applyWorkspaceConfig(_ config: WorkspaceProjectConfig) -> Bool {
        guard remoteEndpoint == nil else { return false }
        let wasMultiProject = isMultiProject
        let previousProjects = projectGroups.map(\.project)

        if config.isMultiProject {
            let existingByID = Dictionary(uniqueKeysWithValues: projectGroups.map { ($0.id, $0) })
            let nextGroups = config.allProjects.map { project -> FileTreeProjectGroup in
                let relative = project.relativeDisplayPath(from: config.rootURL)
                if let existing = existingByID[project.id],
                   existing.project == project,
                   existing.relativeDisplayPath == relative {
                    existing.onMutation = { [weak self] in self?.notifyTreeChanged() }
                    return existing
                }
                return FileTreeProjectGroup(
                    project: project,
                    relativeDisplayPath: relative,
                    onMutation: { [weak self] in self?.notifyTreeChanged() }
                )
            }
            isMultiProject = true
            projectGroups = nextGroups
            isLoading = false
            errorMessage = nil
            for group in nextGroups where isProjectGroupExpanded(group) {
                group.loadChildrenIfNeeded()
            }
            if let rootURL {
                installDirectoryWatcher(for: rootURL)
            }
            saveCurrentRootState()
            notifyTreeChanged()
            return !wasMultiProject || previousProjects != config.allProjects
        } else {
            isMultiProject = false
            projectGroups = []
            if let rootURL {
                installDirectoryWatcher(for: rootURL)
            }
            saveCurrentRootState()
            notifyTreeChanged()
            return wasMultiProject
        }
    }

    private func loadWorkspace(_ url: URL, loadID: UUID) {
        guard remoteEndpoint == nil else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            let config = WorkspaceProjectConfig.load(for: url)
            if config.isMultiProject {
                await MainActor.run { [weak self] in
                    guard let self, self.remoteEndpoint == nil, self.rootLoadID == loadID, self.rootURL == url else { return }
                    self.applyWorkspaceConfig(config)
                    self.scheduleSearch()
                }
                return
            }

            let result = Result { try FileTreeEntry.readDirectoryBounded(url) }
            await MainActor.run { [weak self] in
                guard let self, self.remoteEndpoint == nil, self.rootLoadID == loadID, self.rootURL == url else { return }
                self.isMultiProject = false
                self.projectGroups = []
                self.isLoading = false
                switch result {
                case .success(let listing):
                    self.children = FileTreeNode.reconcile(
                        listing.entries,
                        with: self.children,
                        onMutation: { [weak self] in self?.notifyTreeChanged() }
                    )
                    self.isRootTruncated = listing.isTruncated
                    self.errorMessage = nil
                case .failure(let error):
                    self.children = []
                    self.isRootTruncated = false
                    self.errorMessage = error.localizedDescription
                }
                self.saveCurrentRootState()
                self.notifyTreeChanged()
            }
        }
    }

    private func loadRootChildren(_ url: URL, loadID: UUID) {
        guard remoteEndpoint == nil else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try FileTreeEntry.readDirectoryBounded(url) }
            await MainActor.run { [weak self] in
                guard let self, self.remoteEndpoint == nil, self.rootLoadID == loadID, self.rootURL == url else { return }
                self.isLoading = false
                switch result {
                case .success(let listing):
                    self.children = FileTreeNode.reconcile(
                        listing.entries,
                        with: self.children,
                        onMutation: { [weak self] in self?.notifyTreeChanged() }
                    )
                    self.isRootTruncated = listing.isTruncated
                    self.errorMessage = nil
                case .failure(let error):
                    self.children = []
                    self.isRootTruncated = false
                    self.errorMessage = error.localizedDescription
                }
                self.saveCurrentRootState()
                self.notifyTreeChanged()
            }
        }
    }
}

struct FileTreeEntry: Sendable {
    /// Safety cap on entries per directory (matches Winc's bounded scans).
    static let maxDirectoryEntries = 10_000

    struct DirectoryListing: Sendable {
        let entries: [FileTreeEntry]
        let isTruncated: Bool
    }

    let url: URL
    let isExpandable: Bool
    let isSymlink: Bool
    let remoteEndpoint: RemoteWorkspaceEndpoint?

    init(
        url: URL,
        isExpandable: Bool,
        isSymlink: Bool = false,
        remoteEndpoint: RemoteWorkspaceEndpoint? = nil
    ) {
        self.url = url
        self.isExpandable = isExpandable
        self.isSymlink = isSymlink
        self.remoteEndpoint = remoteEndpoint
    }

    static func readDirectory(_ url: URL) throws -> [Self] {
        try readDirectoryBounded(url).entries
    }

    static func readDirectoryBounded(_ url: URL) throws -> DirectoryListing {
        let raw = try FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []
        )
        let isTruncated = raw.count > maxDirectoryEntries
        let slice = isTruncated ? raw.prefix(maxDirectoryEntries) : raw[...]
        let entries: [Self] = slice.compactMap { itemURL in
            guard let values = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else {
                return nil
            }
            let symlink = values.isSymbolicLink == true
            return Self(
                url: itemURL.standardizedFileURL,
                isExpandable: values.isDirectory == true && !symlink,
                isSymlink: symlink
            )
        }
        return DirectoryListing(entries: entries, isTruncated: isTruncated)
    }
}

@MainActor
final class FileTreeNode: ObservableObject, Identifiable {
    let id: String
    let url: URL
    let name: String
    let isExpandable: Bool
    let isSymlink: Bool
    let scopeID: String?
    private(set) var remoteEndpoint: RemoteWorkspaceEndpoint?
    private var remoteDirectoryReader: FileTreeSidebarModel.RemoteDirectoryReader?
    var onMutation: (() -> Void)?

    @Published private(set) var children: [FileTreeNode] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var isTruncated: Bool = false
    private(set) var didLoadChildren = false

    private var loadID = UUID()

    init(
        entry: FileTreeEntry,
        scopeID: String? = nil,
        remoteDirectoryReader: FileTreeSidebarModel.RemoteDirectoryReader? = nil,
        onMutation: (() -> Void)? = nil
    ) {
        url = entry.url
        let rawPath = url.path(percentEncoded: false)
        self.scopeID = scopeID
        self.remoteEndpoint = entry.remoteEndpoint
        self.remoteDirectoryReader = remoteDirectoryReader
        self.onMutation = onMutation
        id = scopeID.map { "\($0)::\(rawPath)" } ?? rawPath
        name = url.lastPathComponent.isEmpty ? rawPath : url.lastPathComponent
        isExpandable = entry.isExpandable
        isSymlink = entry.isSymlink
    }

    func updateRemoteEndpoint(_ endpoint: RemoteWorkspaceEndpoint) {
        remoteEndpoint = endpoint
        for child in children {
            child.updateRemoteEndpoint(endpoint)
        }
    }

    static func reconcile(
        _ entries: [FileTreeEntry],
        with existing: [FileTreeNode],
        scopeID: String? = nil,
        remoteDirectoryReader: FileTreeSidebarModel.RemoteDirectoryReader? = nil,
        onMutation: (() -> Void)? = nil
    ) -> [FileTreeNode] {
        let byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        return entries.map { entry in
            let rawPath = entry.url.path(percentEncoded: false)
            let entryID = scopeID.map { "\($0)::\(rawPath)" } ?? rawPath
            if let node = byID[entryID],
               node.isExpandable == entry.isExpandable,
               node.isSymlink == entry.isSymlink,
               (node.remoteEndpoint != nil) == (entry.remoteEndpoint != nil) {
                if let nextEndpoint = entry.remoteEndpoint, node.remoteEndpoint != nextEndpoint {
                    node.updateRemoteEndpoint(nextEndpoint)
                }
                if let remoteDirectoryReader {
                    node.remoteDirectoryReader = remoteDirectoryReader
                }
                if let onMutation {
                    node.onMutation = onMutation
                }
                return node
            }
            return FileTreeNode(
                entry: entry,
                scopeID: scopeID,
                remoteDirectoryReader: remoteDirectoryReader,
                onMutation: onMutation
            )
        }.sorted(by: sort)
    }

    func invalidateChildren() {
        guard didLoadChildren else { return }
        loadID = UUID()
        didLoadChildren = false
        isLoading = false
        isTruncated = false
        for child in children { child.invalidateChildren() }
        onMutation?()
    }

    func loadChildrenIfNeeded() {
        guard isExpandable, !didLoadChildren else { return }
        didLoadChildren = true
        loadChildren(preserveExistingOnFailure: false)
    }

    func refreshChildren(preserveExistingOnFailure: Bool = false) {
        guard isExpandable else { return }
        didLoadChildren = true
        loadChildren(preserveExistingOnFailure: preserveExistingOnFailure)
    }

    fileprivate func node(withID id: FileTreeNode.ID) -> FileTreeNode? {
        if self.id == id { return self }
        for child in children {
            if let match = child.node(withID: id) { return match }
        }
        return nil
    }

    fileprivate func collectNodes(withURL targetURL: URL, into matches: inout [FileTreeNode]) {
        if WorkspaceProject.trimmedPath(for: url) == WorkspaceProject.trimmedPath(for: targetURL) {
            matches.append(self)
        }
        for child in children {
            child.collectNodes(withURL: targetURL, into: &matches)
        }
    }

    private func loadChildren(preserveExistingOnFailure: Bool = false) {
        isLoading = children.isEmpty
        loadID = UUID()
        let loadID = loadID
        let url = url
        let scopeID = scopeID
        let remoteEndpoint = remoteEndpoint
        let remoteDirectoryReader = remoteDirectoryReader
        onMutation?()
        Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<FileTreeEntry.DirectoryListing, Error>
            if let remoteEndpoint {
                let remotePath = WorkspaceTargetResolver.normalizeRemotePath(url.path(percentEncoded: false))
                let listing: (entries: [RemoteWorkspaceEntry], isTruncated: Bool)?
                if let remoteDirectoryReader {
                    listing = remoteDirectoryReader(remotePath, remoteEndpoint)
                } else {
                    listing = RemoteWorkspaceFS.readDirectoryBounded(
                        path: remotePath,
                        endpoint: remoteEndpoint
                    )
                }
                if let listing {
                    let entries = listing.entries.map {
                        FileTreeEntry(
                            url: URL(fileURLWithPath: $0.fullPath, isDirectory: $0.isDirectory),
                            isExpandable: $0.isDirectory && !$0.isSymlink,
                            isSymlink: $0.isSymlink,
                            remoteEndpoint: remoteEndpoint
                        )
                    }
                    result = .success(FileTreeEntry.DirectoryListing(entries: entries, isTruncated: listing.isTruncated))
                } else {
                    result = .failure(NSError(domain: "RemoteWorkspaceFS", code: -1, userInfo: [
                        NSLocalizedDescriptionKey: "Unable to list remote directory",
                    ]))
                }
            } else {
                result = Result { try FileTreeEntry.readDirectoryBounded(url) }
            }
            await MainActor.run { [weak self] in
                guard let self, self.loadID == loadID else { return }
                self.isLoading = false
                switch result {
                case .success(let listing):
                    self.children = Self.reconcile(
                        listing.entries,
                        with: self.children,
                        scopeID: scopeID,
                        remoteDirectoryReader: remoteDirectoryReader,
                        onMutation: self.onMutation
                    )
                    self.isTruncated = listing.isTruncated
                    self.errorMessage = nil
                case .failure(let error):
                    if !(preserveExistingOnFailure && !self.children.isEmpty) {
                        self.children = []
                        self.isTruncated = false
                        self.errorMessage = error.localizedDescription
                    }
                }
                self.onMutation?()
            }
        }
    }

    fileprivate static func sort(_ lhs: FileTreeNode, _ rhs: FileTreeNode) -> Bool {
        if lhs.isExpandable != rhs.isExpandable {
            return lhs.isExpandable
        }

        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }
}

struct UpdateOverlay: View {
    var body: some View {
        if let appDelegate = NSApp.delegate as? AppDelegate {
            VStack {
                Spacer()

                HStack {
                    Spacer()
                    UpdatePill(model: appDelegate.updateViewModel)
                        .padding(.bottom, 9)
                        .padding(.trailing, 9)
                }
            }
        }
    }
}

struct DebugBuildWarningView: View {
    @State private var isPopover = false

    var body: some View {
        HStack {
            Spacer()

            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.yellow)

            Text("You're running a debug build of Adeck! Performance will be degraded.")
                .padding(.all, 8)
                .popover(isPresented: $isPopover, arrowEdge: .bottom) {
                    Text("""
                    Debug builds of Adeck are very slow and you may experience
                    performance problems. Debug builds are only recommended during
                    development.
                    """)
                    .padding(.all)
                }

            Spacer()
        }
        .background(Color(.windowBackgroundColor))
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Debug build warning")
        .accessibilityValue("Debug builds of Adeck are very slow and you may experience performance problems. Debug builds are only recommended during development.")
        .accessibilityAddTraits(.isStaticText)
        .onTapGesture {
            isPopover = true
        }
    }
}
