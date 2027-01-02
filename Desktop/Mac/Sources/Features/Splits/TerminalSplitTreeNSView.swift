#if os(macOS)
import AppKit
import SwiftUI
import GhosttyKit

/// Pure AppKit split-tree layout container for `SplitTree<Ghostty.SurfaceView>`.
///
/// Replaces SwiftUI's nested `TerminalSplitTreeView` + `SplitView` + `GeometryReader`
/// recursion with direct manual `layout()`, native AppKit resize dividers, and
/// identity-stable leaf caching by `surfaceView.id`.
@MainActor
final class TerminalSplitTreeNSView: NSView {
    struct LayoutItem: Equatable {
        let surfaceID: UUID
        let frame: CGRect
    }

    struct DividerItem {
        let node: SplitTree<Ghostty.SurfaceView>.Node
        let direction: SplitTree<Ghostty.SurfaceView>.Direction
        let containerRect: CGRect
        let dividerFrame: CGRect
        let visibleLineFrame: CGRect
    }

    private static let dividerVisibleThickness: CGFloat = 1
    private static let dividerHitThickness: CGFloat = 6
    private static let minPaneSize: CGFloat = 10

    private let ghostty: Ghostty.App
    private var tree: SplitTree<Ghostty.SurfaceView> = .init()
    private var lastFocusedSurface: Weak<Ghostty.SurfaceView>?
    private var isInteractiveResizing: Bool = false
    private var paneVisualSessions: [UUID: VisualAgentSessionBinding] = [:]

    var onSplitOperation: ((TerminalSplitOperation) -> Void)?
    var onResizeStateChange: ((Bool, String) -> Void)?
    var onPaneActivate: ((Ghostty.SurfaceView) -> Void)?
    var onPaneReturnToTerminal: ((Ghostty.SurfaceView) -> Void)?
    var onPaneStartNewSession: ((VisualAgentSessionBinding) -> Void)?

    private var leafHostsByID: [UUID: LeafHostEntry] = [:]
    private var activeDividerViews: [SplitDividerNSView] = []
    private var dividerPool: [SplitDividerNSView] = []

    private final class LeafHostEntry {
        let state: TerminalSplitLeafHostState
        let hostingView: NSHostingView<TerminalSplitLeafHostView>

        init(state: TerminalSplitLeafHostState, hostingView: NSHostingView<TerminalSplitLeafHostView>) {
            self.state = state
            self.hostingView = hostingView
        }
    }

    init(ghostty: Ghostty.App) {
        self.ghostty = ghostty
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .vertical)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    /// Active leaf host count (exposed for unit tests).
    var cachedLeafCount: Int { leafHostsByID.count }

    /// Active split divider count (exposed for unit tests).
    var visibleDividerCount: Int { activeDividerViews.count }

    /// Surface IDs whose leaf host is currently rendering a per-pane Visual Agent view (exposed for unit tests).
    var renderedVisualSessionSurfaceIDs: Set<UUID> {
        Set(leafHostsByID.compactMap { $0.value.state.visualAgentSession != nil ? $0.key : nil })
    }

    /// Surface ID currently propagated as focused to leaf hosts (exposed for unit tests).
    var renderedLastFocusedSurfaceID: UUID? {
        lastFocusedSurface?.value?.id
    }

    func update(
        tree: SplitTree<Ghostty.SurfaceView>,
        lastFocusedSurface: Weak<Ghostty.SurfaceView>?,
        isInteractiveResizing: Bool,
        paneVisualSessions: [UUID: VisualAgentSessionBinding] = [:]
    ) {
        self.tree = tree
        self.lastFocusedSurface = lastFocusedSurface
        self.isInteractiveResizing = isInteractiveResizing
        self.paneVisualSessions = paneVisualSessions
        syncLeafHosts()
        syncDividerViews()
        needsLayout = true
    }

    func teardown() {
        for entry in leafHostsByID.values {
            entry.hostingView.removeFromSuperview()
        }
        leafHostsByID.removeAll()
        for divider in activeDividerViews {
            divider.resetForPool()
            divider.removeFromSuperview()
        }
        activeDividerViews.removeAll()
        dividerPool.removeAll()
    }

    // MARK: - Pure Layout Math (Unit-Testable)

    static func computeLayout<ViewType: NSView & Codable & Identifiable>(
        root: SplitTree<ViewType>.Node?,
        zoomed: SplitTree<ViewType>.Node?,
        in bounds: CGRect
    ) -> [(view: ViewType, frame: CGRect)] {
        guard let activeRoot = zoomed ?? root, bounds.width > 0, bounds.height > 0 else {
            return []
        }
        var results: [(ViewType, CGRect)] = []
        collectLeaves(node: activeRoot, rect: bounds, into: &results)
        return results
    }

    private static func collectLeaves<ViewType: NSView & Codable & Identifiable>(
        node: SplitTree<ViewType>.Node,
        rect: CGRect,
        into results: inout [(ViewType, CGRect)]
    ) {
        switch node {
        case .leaf(let view):
            results.append((view, rect))
        case .split(let split):
            let (firstRect, secondRect, _, _) = splitRects(
                for: split.direction,
                ratio: CGFloat(split.ratio),
                in: rect
            )
            collectLeaves(node: split.left, rect: firstRect, into: &results)
            collectLeaves(node: split.right, rect: secondRect, into: &results)
        }
    }

    static func splitRects(
        for direction: SplitTree<Ghostty.SurfaceView>.Direction,
        ratio: CGFloat,
        in rect: CGRect
    ) -> (first: CGRect, second: CGRect, dividerHit: CGRect, dividerLine: CGRect) {
        splitRectsGeneric(direction: direction == .horizontal, ratio: ratio, in: rect)
    }

    private static func splitRects<ViewType: NSView & Codable & Identifiable>(
        for direction: SplitTree<ViewType>.Direction,
        ratio: CGFloat,
        in rect: CGRect
    ) -> (first: CGRect, second: CGRect, dividerHit: CGRect, dividerLine: CGRect) {
        splitRectsGeneric(direction: direction == .horizontal, ratio: ratio, in: rect)
    }

    private static func splitRectsGeneric(
        direction isHorizontal: Bool,
        ratio: CGFloat,
        in rect: CGRect
    ) -> (first: CGRect, second: CGRect, dividerHit: CGRect, dividerLine: CGRect) {
        let clampedRatio = min(max(ratio, 0.05), 0.95)
        let vis = dividerVisibleThickness
        let hit = dividerHitThickness

        if isHorizontal {
            let maxFirst = max(minPaneSize, rect.width - minPaneSize - vis)
            let firstW = floor(min(max(minPaneSize, (rect.width - vis) * clampedRatio), maxFirst))
            let secondX = rect.minX + firstW + vis
            let secondW = max(0, rect.maxX - secondX)
            let firstRect = CGRect(x: rect.minX, y: rect.minY, width: firstW, height: rect.height)
            let secondRect = CGRect(x: secondX, y: rect.minY, width: secondW, height: rect.height)
            let hitRect = CGRect(
                x: rect.minX + firstW - floor((hit - vis) * 0.5),
                y: rect.minY,
                width: hit,
                height: rect.height
            )
            let lineRect = CGRect(x: rect.minX + firstW, y: rect.minY, width: vis, height: rect.height)
            return (firstRect, secondRect, hitRect, lineRect)
        } else {
            let maxFirst = max(minPaneSize, rect.height - minPaneSize - vis)
            let firstH = floor(min(max(minPaneSize, (rect.height - vis) * clampedRatio), maxFirst))
            let secondY = rect.minY + firstH + vis
            let secondH = max(0, rect.maxY - secondY)
            let firstRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: firstH)
            let secondRect = CGRect(x: rect.minX, y: secondY, width: rect.width, height: secondH)
            let hitRect = CGRect(
                x: rect.minX,
                y: rect.minY + firstH - floor((hit - vis) * 0.5),
                width: rect.width,
                height: hit
            )
            let lineRect = CGRect(x: rect.minX, y: rect.minY + firstH, width: rect.width, height: vis)
            return (firstRect, secondRect, hitRect, lineRect)
        }
    }

    // MARK: - Leaf Host Caching & Layout

    private func attachLeafHostingView(_ hosting: NSView) {
        if let firstDivider = activeDividerViews.first, firstDivider.superview === self {
            addSubview(hosting, positioned: .below, relativeTo: firstDivider)
        } else {
            addSubview(hosting)
        }
    }

    private func syncLeafHosts() {
        let activeNode = tree.zoomed ?? tree.root
        let visibleLeaves = activeNode?.leaves() ?? []
        let visibleIDs = Set(visibleLeaves.map(\.id))
        let isSplit = visibleLeaves.count > 1

        // Remove leaves that are no longer in the active tree.
        for (id, entry) in leafHostsByID where !visibleIDs.contains(id) {
            entry.hostingView.removeFromSuperview()
            leafHostsByID.removeValue(forKey: id)
        }

        // Reuse or create leaf hosting views keyed by surfaceView.id.
        for surface in visibleLeaves {
            let leafVisualSession = paneVisualSessions[surface.id]
            if let existing = leafHostsByID[surface.id] {
                if existing.state.isSplit != isSplit {
                    existing.state.isSplit = isSplit
                }
                if existing.state.lastFocusedSurface?.value !== lastFocusedSurface?.value {
                    existing.state.lastFocusedSurface = lastFocusedSurface
                }
                if existing.state.isInteractiveResizing != isInteractiveResizing {
                    existing.state.isInteractiveResizing = isInteractiveResizing
                }
                if existing.state.visualAgentSession != leafVisualSession {
                    existing.state.visualAgentSession = leafVisualSession
                }
                if existing.hostingView.superview !== self {
                    attachLeafHostingView(existing.hostingView)
                }
            } else {
                let state = TerminalSplitLeafHostState(
                    surfaceView: surface,
                    isSplit: isSplit,
                    lastFocusedSurface: lastFocusedSurface,
                    isInteractiveResizing: isInteractiveResizing,
                    visualAgentSession: leafVisualSession
                )
                let rootView = TerminalSplitLeafHostView(
                    ghostty: ghostty,
                    state: state,
                    onDropOperation: { [weak self] op in
                        self?.onSplitOperation?(op)
                    },
                    onActivatePane: { [weak self, weak surface] in
                        guard let surface else { return }
                        self?.onPaneActivate?(surface)
                    },
                    onReturnToTerminal: { [weak self, weak surface] in
                        guard let surface else { return }
                        self?.onPaneReturnToTerminal?(surface)
                    },
                    onStartNewSession: { [weak self] binding in
                        self?.onPaneStartNewSession?(binding)
                    }
                )
                let hosting = NSHostingView(rootView: rootView)
                hosting.sizingOptions = []
                hosting.setContentHuggingPriority(.defaultLow, for: .horizontal)
                hosting.setContentHuggingPriority(.defaultLow, for: .vertical)
                hosting.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                hosting.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
                attachLeafHostingView(hosting)
                leafHostsByID[surface.id] = LeafHostEntry(state: state, hostingView: hosting)
            }
        }
    }

    private static func collectSplitNodes(
        in node: SplitTree<Ghostty.SurfaceView>.Node?,
        into nodes: inout [SplitTree<Ghostty.SurfaceView>.Node]
    ) {
        guard let node else { return }
        switch node {
        case .leaf:
            return
        case .split(let split):
            collectSplitNodes(in: split.left, into: &nodes)
            collectSplitNodes(in: split.right, into: &nodes)
            nodes.append(node)
        }
    }

    /// Synchronizes divider subviews outside of `layout()` so AppKit's display cycle
    /// never encounters `removeFromSuperview()` / `addSubview()` (and the resulting
    /// `_postWindowNeedsUpdateConstraints` exception) mid-layout.
    private func syncDividerViews() {
        var splitNodes: [SplitTree<Ghostty.SurfaceView>.Node] = []
        Self.collectSplitNodes(in: tree.zoomed ?? tree.root, into: &splitNodes)
        let requiredCount = splitNodes.count

        while activeDividerViews.count > requiredCount {
            let div = activeDividerViews.removeLast()
            div.resetForPool()
            div.removeFromSuperview()
            if dividerPool.count < 16 {
                dividerPool.append(div)
            }
        }

        while activeDividerViews.count < requiredCount {
            let dividerView = dividerPool.popLast() ?? SplitDividerNSView(frame: .zero)
            addSubview(dividerView)
            activeDividerViews.append(dividerView)
        }

        let dividerColor = NSColor(ghostty.config.splitDividerColor)
        for (idx, node) in splitNodes.enumerated() {
            let direction: SplitTree<Ghostty.SurfaceView>.Direction = switch node {
            case .split(let split): split.direction
            case .leaf: .horizontal
            }
            activeDividerViews[idx].updateBehavior(
                direction: direction,
                color: dividerColor,
                onDragStateChange: { [weak self] active in
                    self?.onResizeStateChange?(active, "split-\(idx)")
                },
                onDragRatio: { [weak self] ratio in
                    self?.onSplitOperation?(.resize(.init(node: node, ratio: ratio)))
                },
                onDoubleClick: { [weak self] in
                    guard let self, let surface = node.leftmostLeaf().surface else { return }
                    self.ghostty.splitEqualize(surface: surface)
                }
            )
        }
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0 else { return }
        guard let activeRoot = tree.zoomed ?? tree.root else { return }

        var dividers: [DividerItem] = []
        layoutNode(activeRoot, in: bounds, dividers: &dividers)

        let dividerColor = NSColor(ghostty.config.splitDividerColor)
        let count = min(activeDividerViews.count, dividers.count)
        for idx in 0..<count {
            let item = dividers[idx]
            activeDividerViews[idx].updateGeometry(
                direction: item.direction,
                color: dividerColor,
                containerRect: item.containerRect,
                frame: item.dividerFrame
            )
        }
    }

    private func layoutNode(
        _ node: SplitTree<Ghostty.SurfaceView>.Node,
        in rect: CGRect,
        dividers: inout [DividerItem]
    ) {
        switch node {
        case .leaf(let surface):
            if let hostingView = leafHostsByID[surface.id]?.hostingView,
               hostingView.frame != rect {
                hostingView.frame = rect
            }
        case .split(let split):
            let (firstRect, secondRect, hitRect, lineRect) = Self.splitRects(
                for: split.direction,
                ratio: CGFloat(split.ratio),
                in: rect
            )
            layoutNode(split.left, in: firstRect, dividers: &dividers)
            layoutNode(split.right, in: secondRect, dividers: &dividers)
            dividers.append(DividerItem(
                node: node,
                direction: split.direction,
                containerRect: rect,
                dividerFrame: hitRect,
                visibleLineFrame: lineRect
            ))
        }
    }
}

// MARK: - Native AppKit Split Divider

@MainActor
private final class SplitDividerNSView: NSView {
    private let lineLayer = CALayer()
    private var direction: SplitTree<Ghostty.SurfaceView>.Direction = .horizontal
    private var containerRect: CGRect = .zero
    private var dividerColor: NSColor = .separatorColor
    private var onDragStateChange: ((Bool) -> Void)?
    private var onDragRatio: ((Double) -> Void)?
    private var onDoubleClick: (() -> Void)?
    private var trackingAreaRef: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(lineLayer)
        updateLineColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func resetForPool() {
        onDragStateChange = nil
        onDragRatio = nil
        onDoubleClick = nil
        containerRect = .zero
        frame = .zero
    }

    func updateBehavior(
        direction: SplitTree<Ghostty.SurfaceView>.Direction,
        color: NSColor,
        onDragStateChange: @escaping (Bool) -> Void,
        onDragRatio: @escaping (Double) -> Void,
        onDoubleClick: @escaping () -> Void
    ) {
        let directionChanged = self.direction != direction
        self.direction = direction
        self.onDragStateChange = onDragStateChange
        self.onDragRatio = onDragRatio
        self.onDoubleClick = onDoubleClick
        if lineLayer.backgroundColor == nil || self.dividerColor != color {
            self.dividerColor = color
            updateLineColor()
        }
        if directionChanged {
            updateLineLayerFrame()
            window?.invalidateCursorRects(for: self)
        }
    }

    func updateGeometry(
        direction: SplitTree<Ghostty.SurfaceView>.Direction,
        color: NSColor,
        containerRect: CGRect,
        frame newFrame: CGRect
    ) {
        let directionChanged = self.direction != direction
        self.direction = direction
        self.containerRect = containerRect
        if lineLayer.backgroundColor == nil || self.dividerColor != color {
            self.dividerColor = color
            updateLineColor()
        }
        let frameChanged = self.frame != newFrame
        if frameChanged {
            self.frame = newFrame
        }
        if directionChanged || frameChanged {
            updateLineLayerFrame()
        }
    }

    override func layout() {
        super.layout()
        updateLineLayerFrame()
    }

    private func updateLineLayerFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch direction {
        case .horizontal:
            let x = floor((bounds.width - 1) * 0.5)
            lineLayer.frame = CGRect(x: x, y: 0, width: 1, height: bounds.height)
        case .vertical:
            let y = floor((bounds.height - 1) * 0.5)
            lineLayer.frame = CGRect(x: 0, y: y, width: bounds.width, height: 1)
        }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLineColor()
    }

    private func updateLineColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            lineLayer.backgroundColor = dividerColor.cgColor
            CATransaction.commit()
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        let cursor: NSCursor = direction == .horizontal ? .resizeLeftRight : .resizeUpDown
        addCursorRect(bounds, cursor: cursor)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        guard let superview else { return }
        onDragStateChange?(true)
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let pt = superview.convert(next.locationInWindow, from: nil)
            let ratio: Double
            switch direction {
            case .horizontal:
                let clamped = min(max(10, pt.x - containerRect.minX), max(10, containerRect.width - 10))
                ratio = Double(clamped / max(1, containerRect.width))
            case .vertical:
                let clamped = min(max(10, pt.y - containerRect.minY), max(10, containerRect.height - 10))
                ratio = Double(clamped / max(1, containerRect.height))
            }
            onDragRatio?(ratio)
            if next.type == .leftMouseUp {
                break
            }
        }
        onDragStateChange?(false)
    }
}

// MARK: - Thin Leaf Surface Host

@MainActor
private final class TerminalSplitLeafHostState: ObservableObject {
    let surfaceView: Ghostty.SurfaceView
    @Published var isSplit: Bool
    @Published var lastFocusedSurface: Weak<Ghostty.SurfaceView>?
    @Published var isInteractiveResizing: Bool
    @Published var visualAgentSession: VisualAgentSessionBinding?

    init(
        surfaceView: Ghostty.SurfaceView,
        isSplit: Bool,
        lastFocusedSurface: Weak<Ghostty.SurfaceView>?,
        isInteractiveResizing: Bool,
        visualAgentSession: VisualAgentSessionBinding? = nil
    ) {
        self.surfaceView = surfaceView
        self.isSplit = isSplit
        self.lastFocusedSurface = lastFocusedSurface
        self.isInteractiveResizing = isInteractiveResizing
        self.visualAgentSession = visualAgentSession
    }
}

private struct TerminalSplitLeafHostView: View {
    @ObservedObject var ghostty: Ghostty.App
    @ObservedObject var state: TerminalSplitLeafHostState
    let onDropOperation: (TerminalSplitOperation) -> Void
    let onActivatePane: () -> Void
    let onReturnToTerminal: () -> Void
    let onStartNewSession: (VisualAgentSessionBinding) -> Void

    @State private var dropZone: TerminalSplitDropZone?
    @State private var isSelfDragging: Bool = false

    var body: some View {
        GeometryReader { geo in
            TerminalSplitPaneContentView(
                surfaceView: state.surfaceView,
                isSplit: state.isSplit,
                visualBinding: state.visualAgentSession,
                onActivatePane: onActivatePane,
                onReturnToTerminal: onReturnToTerminal,
                onStartNewSession: onStartNewSession
            )
            .environmentObject(ghostty)
            .ghosttyLastFocusedSurface(state.lastFocusedSurface)
            .environment(\.ghosttyIsInteractiveResizing, state.isInteractiveResizing)
            .background {
                if !isSelfDragging {
                    Color.clear
                        .onDrop(of: [.ghosttySurfaceId], delegate: LeafDropDelegate(
                            dropZone: $dropZone,
                            viewSize: geo.size,
                            destinationSurface: state.surfaceView,
                            action: onDropOperation
                        ))
                }
            }
            .overlay {
                if !isSelfDragging, let dropZone {
                    dropZone.overlay(in: geo)
                        .allowsHitTesting(false)
                }
            }
            .onPreferenceChange(Ghostty.DraggingSurfaceKey.self) { value in
                isSelfDragging = value == state.surfaceView.id
                if isSelfDragging {
                    dropZone = nil
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Terminal pane")
        }
    }

    private struct LeafDropDelegate: DropDelegate {
        @Binding var dropZone: TerminalSplitDropZone?
        let viewSize: CGSize
        let destinationSurface: Ghostty.SurfaceView
        let action: (TerminalSplitOperation) -> Void

        func validateDrop(info: DropInfo) -> Bool {
            info.hasItemsConforming(to: [.ghosttySurfaceId])
        }

        func dropEntered(info: DropInfo) {
            dropZone = .calculate(at: info.location, in: viewSize)
        }

        func dropUpdated(info: DropInfo) -> DropProposal? {
            guard dropZone != nil else { return DropProposal(operation: .forbidden) }
            dropZone = .calculate(at: info.location, in: viewSize)
            return DropProposal(operation: .move)
        }

        func dropExited(info: DropInfo) {
            dropZone = nil
        }

        func performDrop(info: DropInfo) -> Bool {
            let zone = TerminalSplitDropZone.calculate(at: info.location, in: viewSize)
            dropZone = nil
            guard let provider = info.itemProviders(for: [.ghosttySurfaceId]).first else { return false }
            _ = provider.loadTransferable(type: Ghostty.SurfaceView.self) { [weak destinationSurface] result in
                if case .success(let sourceSurface) = result {
                    DispatchQueue.main.async {
                        guard let destinationSurface, sourceSurface !== destinationSurface else { return }
                        action(.drop(.init(payload: sourceSurface, destination: destinationSurface, zone: zone)))
                    }
                }
            }
            return true
        }
    }
}
#endif
