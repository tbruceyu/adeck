import AdeckHUD
import SwiftUI

/// A single operation within the split tree.
///
/// Rather than binding the split tree (which is immutable), any mutable operations are
/// exposed via this enum to the embedder to handle.
enum TerminalSplitOperation {
    case resize(Resize)
    case drop(Drop)

    struct Resize {
        let node: SplitTree<Ghostty.SurfaceView>.Node
        let ratio: Double
    }

    struct Drop {
        /// The surface being dragged.
        let payload: Ghostty.SurfaceView

        /// The surface it was dragged onto
        let destination: Ghostty.SurfaceView

        /// The zone it was dropped to determine how to split the destination.
        let zone: TerminalSplitDropZone
    }
}

struct TerminalSplitTreeView: View {
    let tree: SplitTree<Ghostty.SurfaceView>
    let action: (TerminalSplitOperation) -> Void
    var paneVisualSessions: [UUID: VisualAgentSessionBinding] = [:]
    var onPaneActivate: (Ghostty.SurfaceView) -> Void = { _ in }
    var onPaneReturnToTerminal: (Ghostty.SurfaceView) -> Void = { _ in }
    var onPaneStartNewSession: (VisualAgentSessionBinding) -> Void = { _ in }

    var body: some View {
        if let node = tree.zoomed ?? tree.root {
            TerminalSplitSubtreeView(
                node: node,
                isRoot: node == tree.root,
                action: action,
                paneVisualSessions: paneVisualSessions,
                onPaneActivate: onPaneActivate,
                onPaneReturnToTerminal: onPaneReturnToTerminal,
                onPaneStartNewSession: onPaneStartNewSession
            )
            // This is necessary because we can't rely on SwiftUI's implicit
            // structural identity to detect changes to this view. Due to
            // the tree structure of splits it could result in bad behaviors.
            // See: https://github.com/ghostty-org/ghostty/issues/7546
            .id(node.structuralIdentity)
        }
    }
}

private struct TerminalSplitSubtreeView: View {
    @EnvironmentObject var ghostty: Ghostty.App

    let node: SplitTree<Ghostty.SurfaceView>.Node
    var isRoot: Bool = false
    let action: (TerminalSplitOperation) -> Void
    let paneVisualSessions: [UUID: VisualAgentSessionBinding]
    let onPaneActivate: (Ghostty.SurfaceView) -> Void
    let onPaneReturnToTerminal: (Ghostty.SurfaceView) -> Void
    let onPaneStartNewSession: (VisualAgentSessionBinding) -> Void

    var body: some View {
        switch node {
        case .leaf(let leafView):
            TerminalSplitLeaf(
                surfaceView: leafView,
                isSplit: !isRoot,
                visualBinding: paneVisualSessions[leafView.id],
                action: action,
                onPaneActivate: { onPaneActivate(leafView) },
                onPaneReturnToTerminal: { onPaneReturnToTerminal(leafView) },
                onPaneStartNewSession: onPaneStartNewSession
            )

        case .split(let split):
            let splitViewDirection: SplitViewDirection = switch split.direction {
            case .horizontal: .horizontal
            case .vertical: .vertical
            }

            SplitView(
                splitViewDirection,
                .init(get: {
                    CGFloat(split.ratio)
                }, set: {
                    action(.resize(.init(node: node, ratio: $0)))
                }),
                dividerColor: ghostty.config.splitDividerColor,
                resizeIncrements: .init(width: 1, height: 1),
                left: {
                    TerminalSplitSubtreeView(
                        node: split.left,
                        action: action,
                        paneVisualSessions: paneVisualSessions,
                        onPaneActivate: onPaneActivate,
                        onPaneReturnToTerminal: onPaneReturnToTerminal,
                        onPaneStartNewSession: onPaneStartNewSession
                    )
                },
                right: {
                    TerminalSplitSubtreeView(
                        node: split.right,
                        action: action,
                        paneVisualSessions: paneVisualSessions,
                        onPaneActivate: onPaneActivate,
                        onPaneReturnToTerminal: onPaneReturnToTerminal,
                        onPaneStartNewSession: onPaneStartNewSession
                    )
                },
                onEqualize: {
                    guard let surface = node.leftmostLeaf().surface else { return }
                    ghostty.splitEqualize(surface: surface)
                }
            )
        }
    }
}

/// Shared leaf content container used by both the pure AppKit `TerminalSplitTreeNSView`
/// fast path and the SwiftUI `TerminalSplitTreeView` fallback path.
///
/// Keeps the backing `Ghostty.InspectableSurface` mounted and sized to the split pane
/// so its PTY survives seamlessly, while swapping the visible surface to
/// `AgentSessionDetailView` when this leaf has an active per-pane visual session.
struct TerminalSplitPaneContentView: View {
    @EnvironmentObject private var ghostty: Ghostty.App
    @Environment(\.ghosttyLastFocusedSurface) private var lastFocusedSurface
    @Environment(\.ghosttySurfaceHiddenByOverlay) private var parentHiddenByOverlay

    let surfaceView: Ghostty.SurfaceView
    let isSplit: Bool
    let visualBinding: VisualAgentSessionBinding?
    let onActivatePane: () -> Void
    let onReturnToTerminal: () -> Void
    let onStartNewSession: (VisualAgentSessionBinding) -> Void

    private var isFocusedPane: Bool {
        !isSplit || lastFocusedSurface?.value === surfaceView
    }

    var body: some View {
        ZStack {
            Ghostty.InspectableSurface(
                surfaceView: surfaceView,
                isSplit: isSplit
            )
            .environment(\.ghosttySurfaceHiddenByOverlay, parentHiddenByOverlay || visualBinding != nil)
            .allowsHitTesting(visualBinding == nil)

            if let visualBinding {
                AgentSessionDetailView(
                    record: visualBinding.record,
                    workingDirectory: visualBinding.workingDirectory,
                    initialSearchQuery: visualBinding.initialSearchQuery,
                    initialSearchOptions: visualBinding.initialSearchOptions,
                    initialScrollToTurnID: visualBinding.initialScrollToTurnID,
                    initialScrollToTurnToken: visualBinding.initialScrollToTurnToken,
                    isFullTabCanvas: false,
                    isEmbeddedSplitPane: true,
                    allowsEscapeToClose: true,
                    closeButtonTooltip: ShortcutTooltipFormatter.tooltip(
                        String(localized: "Return to Terminal"),
                        shortcut: "Esc"
                    ),
                    isBootstrapping: visualBinding.isBootstrapping,
                    pendingInitialPrompt: visualBinding.pendingInitialPrompt,
                    initialPromptSkippedToken: visualBinding.initialPromptSkippedToken,
                    isActive: !parentHiddenByOverlay,
                    isFocusedContainer: isFocusedPane,
                    onOpenTerminal: onReturnToTerminal,
                    onStartNewSession: {
                        onStartNewSession(visualBinding)
                    },
                    onLiveSessionRebound: { [weak surfaceView] updatedRecord in
                        guard let surfaceView else { return }
                        (surfaceView.window?.windowController as? BaseTerminalController)?
                            .rebindVisualAgentSession(updatedRecord, forSurfaceID: surfaceView.id)
                    },
                    onClose: onReturnToTerminal
                )
                .id(visualBinding.record.boundLiveSurfaceID ?? visualBinding.record.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .background {
                    SplitPaneActivationBridge(onActivate: onActivatePane)
                }
                .overlay {
                    if isSplit && !isFocusedPane {
                        let overlayOpacity = ghostty.config.unfocusedSplitOpacity
                        if overlayOpacity > 0 {
                            Rectangle()
                                .fill(ghostty.config.unfocusedSplitFill)
                                .allowsHitTesting(false)
                                .opacity(overlayOpacity)
                        }
                    }
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            if isSplit && !parentHiddenByOverlay {
                TerminalSplitShortcutBadgeOverlay(
                    surfaceView: surfaceView,
                    ghostty: ghostty,
                    lastFocusedSurface: lastFocusedSurface
                )
            }
        }
    }
}

/// Isolated leaf overlay for split-pane `⌘[` / `⌘]` navigation badges so
/// Command-key state changes never invalidate the hosted `Ghostty.InspectableSurface`.
private struct TerminalSplitShortcutBadgeOverlay: View {
    let surfaceView: Ghostty.SurfaceView
    let ghostty: Ghostty.App
    let lastFocusedSurface: Weak<Ghostty.SurfaceView>?

    @ObservedObject private var commandKeyMonitor = CommandKeyMonitor.shared

    private var resolvedHint: String? {
        guard commandKeyMonitor.isActive(for: surfaceView.window),
              let controller = surfaceView.window?.windowController as? TerminalController else {
            return nil
        }
        let leaves = controller.surfaceTree.root?.leaves() ?? []
        guard leaves.count > 1 else { return nil }
        let bindings = MainWindowCommandShortcutBindings.live(config: ghostty.config)
        let activeSurfaceID = lastFocusedSurface?.value?.id ?? controller.focusedSurface?.id
        if EmbeddedToolTabsSettings.isEnabled(), controller.embeddedToolDeck.hasOpenTabs {
            let deck = controller.embeddedToolDeck
            let entries = deck.orderedNavigationEntries(terminalSplitIDs: leaves.map(\.id))
            let currentTab: EmbeddedToolTabSlotID = deck.activeTabID.map { .tool($0) } ?? .terminal
            let currentSplit: UUID? = deck.isFocusedGroupShowingToolTab ? nil : activeSurfaceID
            return SplitAndToolTabShortcutResolver.resolveUnified(
                entries: entries,
                currentTab: currentTab,
                currentSplit: currentSplit,
                previousShortcut: bindings.previousSplit,
                nextShortcut: bindings.nextSplit
            ).terminalSplitBadges[surfaceView.id]
        }
        return SplitAndToolTabShortcutResolver.resolveTerminalSplitsOnly(
            orderedSplitIDs: leaves.map(\.id),
            focusedSplitID: activeSurfaceID,
            previousShortcut: bindings.previousSplit,
            nextShortcut: bindings.nextSplit
        )[surfaceView.id]
    }

    var body: some View {
        if let hint = resolvedHint {
            CommandShortcutKeycapBadge(
                shortcut: hint,
                style: .terminalPane,
                compact: false
            )
            .padding(10)
        }
    }
}

/// Passive click observer that marks a split pane as focused when the user clicks
/// anywhere inside its embedded Visual Agent view, without intercepting events or
/// stealing first responder from text inputs or Winc editors.
private struct SplitPaneActivationBridge: NSViewRepresentable {
    let onActivate: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onActivate: onActivate)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onActivate = onActivate
        context.coordinator.attach(to: nsView)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator {
        var onActivate: () -> Void
        private weak var anchorView: NSView?
        private var monitor: Any?

        init(onActivate: @escaping () -> Void) {
            self.onActivate = onActivate
        }

        deinit {
            detach()
        }

        func attach(to view: NSView) {
            anchorView = view
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self,
                      let anchor = self.anchorView,
                      let window = anchor.window,
                      event.window === window,
                      !anchor.isHiddenOrHasHiddenAncestor else {
                    return event
                }
                let rectInWindow = anchor.convert(anchor.bounds, to: nil)
                if rectInWindow.width > 0, rectInWindow.height > 0,
                   rectInWindow.contains(event.locationInWindow) {
                    self.onActivate()
                }
                return event
            }
        }

        func detach() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            anchorView = nil
        }
    }
}

private struct TerminalSplitLeaf: View {
    let surfaceView: Ghostty.SurfaceView
    let isSplit: Bool
    let visualBinding: VisualAgentSessionBinding?
    let action: (TerminalSplitOperation) -> Void
    let onPaneActivate: () -> Void
    let onPaneReturnToTerminal: () -> Void
    let onPaneStartNewSession: (VisualAgentSessionBinding) -> Void

    @State private var dropState: DropState = .idle
    @State private var isSelfDragging: Bool = false

    var body: some View {
        GeometryReader { geometry in
            TerminalSplitPaneContentView(
                surfaceView: surfaceView,
                isSplit: isSplit,
                visualBinding: visualBinding,
                onActivatePane: onPaneActivate,
                onReturnToTerminal: onPaneReturnToTerminal,
                onStartNewSession: onPaneStartNewSession
            )
            .background {
                // If we're dragging ourself, we hide the entire drop zone. This makes
                // it so that a released drop animates back to its source properly
                // so it is a proper invalid drop zone.
                if !isSelfDragging {
                    Color.clear
                        .onDrop(of: [.ghosttySurfaceId], delegate: SplitDropDelegate(
                            dropState: $dropState,
                            viewSize: geometry.size,
                            destinationSurface: surfaceView,
                            action: action
                        ))
                }
            }
            .overlay {
                if !isSelfDragging, case .dropping(let zone) = dropState {
                    zone.overlay(in: geometry)
                        .allowsHitTesting(false)
                }
            }
            .onPreferenceChange(Ghostty.DraggingSurfaceKey.self) { value in
                isSelfDragging = value == surfaceView.id
                if isSelfDragging {
                    dropState = .idle
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Terminal pane")
        }
    }

    private enum DropState: Equatable {
        case idle
        case dropping(TerminalSplitDropZone)
    }

    private struct SplitDropDelegate: DropDelegate {
        @Binding var dropState: DropState
        let viewSize: CGSize
        let destinationSurface: Ghostty.SurfaceView
        let action: (TerminalSplitOperation) -> Void

        func validateDrop(info: DropInfo) -> Bool {
            info.hasItemsConforming(to: [.ghosttySurfaceId])
        }

        func dropEntered(info: DropInfo) {
            dropState = .dropping(.calculate(at: info.location, in: viewSize))
        }

        func dropUpdated(info: DropInfo) -> DropProposal? {
            // For some reason dropUpdated is sent after performDrop is called
            // and we don't want to reset our drop zone to show it so we have
            // to guard on the state here.
            guard case .dropping = dropState else { return DropProposal(operation: .forbidden) }
            dropState = .dropping(.calculate(at: info.location, in: viewSize))
            return DropProposal(operation: .move)
        }

        func dropExited(info: DropInfo) {
            dropState = .idle
        }

        func performDrop(info: DropInfo) -> Bool {
            let zone = TerminalSplitDropZone.calculate(at: info.location, in: viewSize)
            dropState = .idle

            // Load the dropped surface asynchronously using Transferable
            let providers = info.itemProviders(for: [.ghosttySurfaceId])
            guard let provider = providers.first else { return false }

            // Capture action before the async closure
            _ = provider.loadTransferable(type: Ghostty.SurfaceView.self) { [weak destinationSurface] result in
                switch result {
                case .success(let sourceSurface):
                    DispatchQueue.main.async {
                        // Don't allow dropping on self
                        guard let destinationSurface else { return }
                        guard sourceSurface !== destinationSurface else { return }
                        action(.drop(.init(payload: sourceSurface, destination: destinationSurface, zone: zone)))
                    }

                case .failure:
                    break
                }
            }

            return true
        }
    }
}

enum TerminalSplitDropZone: String, Equatable {
    case top
    case bottom
    case left
    case right

    /// Determines which drop zone the cursor is in based on proximity to edges.
    ///
    /// Divides the view into four triangular regions by drawing diagonals from
    /// corner to corner. The drop zone is determined by which edge the cursor
    /// is closest to, creating natural triangular hit regions for each side.
    static func calculate(at point: CGPoint, in size: CGSize) -> TerminalSplitDropZone {
        let relX = point.x / size.width
        let relY = point.y / size.height

        let distToLeft = relX
        let distToRight = 1 - relX
        let distToTop = relY
        let distToBottom = 1 - relY

        let minDist = min(distToLeft, distToRight, distToTop, distToBottom)

        if minDist == distToLeft { return .left }
        if minDist == distToRight { return .right }
        if minDist == distToTop { return .top }
        return .bottom
    }

    @ViewBuilder
    func overlay(in geometry: GeometryProxy) -> some View {
        let overlayColor = AdeckHighlight.accent.opacity(0.3)

        switch self {
        case .top:
            VStack(spacing: 0) {
                Rectangle()
                    .fill(overlayColor)
                    .frame(height: geometry.size.height / 2)
                Spacer()
            }
        case .bottom:
            VStack(spacing: 0) {
                Spacer()
                Rectangle()
                    .fill(overlayColor)
                    .frame(height: geometry.size.height / 2)
            }
        case .left:
            HStack(spacing: 0) {
                Rectangle()
                    .fill(overlayColor)
                    .frame(width: geometry.size.width / 2)
                Spacer()
            }
        case .right:
            HStack(spacing: 0) {
                Spacer()
                Rectangle()
                    .fill(overlayColor)
                    .frame(width: geometry.size.width / 2)
            }
        }
    }
}
