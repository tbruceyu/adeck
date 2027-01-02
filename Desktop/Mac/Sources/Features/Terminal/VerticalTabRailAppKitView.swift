#if os(macOS)
import AppKit
import AdeckHUD
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Shared visual constants matching the borderless tree SwiftUI `VerticalTabRail`
/// and `AdeckDaemonRailSectionView` pixel-for-pixel while running purely on AppKit.
private enum AppKitTabRailMetrics {
    static let accent = AdeckHighlight.nsAccent
    static let groupTopPadding: CGFloat = 4
    static let groupGap: CGFloat = 4
    static let subGroupGap: CGFloat = 2
    static let groupHeaderHeight: CGFloat = 26
    static let subGroupHeaderHeight: CGFloat = 24
    static let groupHeaderGap: CGFloat = 1
    static let rowHeight: CGFloat = 25
    static let rowSpacing: CGFloat = 1
    static let dividerHeight: CGFloat = 20
    static let outerHorizontalInset: CGFloat = 8
    static let treeIndentStep: CGFloat = 16
    static let headerInnerHorizontalInset: CGFloat = 6
    static let chevronWidth: CGFloat = 12
    /// Center X of top-level vertical tree guide lines (`8 + 6 + 6 = 20pt`),
    /// aligned pixel-for-pixel with Bots' disclosure chevron and guide line.
    static let topLevelGuideCenterX: CGFloat =
        outerHorizontalInset + headerInnerHorizontalInset + chevronWidth * 0.5
    /// Center X of nested sub-project vertical tree guide lines (`24 + 6 + 6 = 36pt`).
    static let subGroupGuideCenterX: CGFloat =
        outerHorizontalInset + treeIndentStep + headerInnerHorizontalInset + chevronWidth * 0.5
    static let groupCornerRadius: CGFloat = 8
    static let subGroupCornerRadius: CGFloat = 7
    static let headerCornerRadius: CGFloat = 6.5
    static let subHeaderCornerRadius: CGFloat = 6
    static let rowCornerRadius: CGFloat = 6

    /// Measures the true frame width an `NSTextField` needs to render without
    /// ellipsis truncation. `intrinsicContentSize.width` omits `NSTextFieldCell`'s
    /// 4pt horizontal text inset, causing premature `…` clipping when used directly.
    @MainActor
    static func fullTextFieldWidth(_ field: NSTextField) -> CGFloat {
        let unbounded = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        return ceil(field.sizeThatFits(unbounded).width) + 1
    }
}

/// Pure AppKit virtualized vertical tab rail backed by a single view-based
/// `NSTableView` with cell reuse, borderless colored tree guide lines aligned
/// with the Bots roster, native `NSMenu` context menus, native drag-and-drop
/// reordering, `NSTrackingArea` hover cards, and O(1) selection updates on tab
/// switches (zero full-list reloads or SwiftUI diffs).
@MainActor
final class VerticalTabRailAppKitView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    struct RowInsets: Equatable {
        var top: CGFloat = 0
        var bottom: CGFloat = 0
        var leading: CGFloat = AppKitTabRailMetrics.outerHorizontalInset
        var trailing: CGFloat = AppKitTabRailMetrics.outerHorizontalInset

        init(
            top: CGFloat = 0,
            bottom: CGFloat = 0,
            leading: CGFloat = AppKitTabRailMetrics.outerHorizontalInset,
            trailing: CGFloat = AppKitTabRailMetrics.outerHorizontalInset
        ) {
            self.top = top
            self.bottom = bottom
            self.leading = leading
            self.trailing = trailing
        }

        init(
            top: CGFloat = 0,
            bottom: CGFloat = 0,
            horizontal: CGFloat
        ) {
            self.top = top
            self.bottom = bottom
            self.leading = horizontal
            self.trailing = horizontal
        }
    }

    struct TreeGuideSpan {
        let groupID: String
        let firstChildRow: Int
        let lastChildRow: Int
        let bottomTailInset: CGFloat
        let centerX: CGFloat
        let color: NSColor
        var isActive: Bool
    }

    struct GroupCardSpan {
        let groupID: String
        let firstRow: Int
        let lastRow: Int
        let topOffset: CGFloat
        let bottomInset: CGFloat
        let leadingInset: CGFloat
        let trailingInset: CGFloat
        let cornerRadius: CGFloat
        let color: NSColor

        init(
            groupID: String,
            firstRow: Int,
            lastRow: Int,
            topOffset: CGFloat,
            bottomInset: CGFloat,
            horizontalInset: CGFloat,
            cornerRadius: CGFloat,
            color: NSColor
        ) {
            self.groupID = groupID
            self.firstRow = firstRow
            self.lastRow = lastRow
            self.topOffset = topOffset
            self.bottomInset = bottomInset
            self.leadingInset = horizontalInset
            self.trailingInset = horizontalInset
            self.cornerRadius = cornerRadius
            self.color = color
        }

        init(
            groupID: String,
            firstRow: Int,
            lastRow: Int,
            topOffset: CGFloat,
            bottomInset: CGFloat,
            leadingInset: CGFloat,
            trailingInset: CGFloat,
            cornerRadius: CGFloat,
            color: NSColor
        ) {
            self.groupID = groupID
            self.firstRow = firstRow
            self.lastRow = lastRow
            self.topOffset = topOffset
            self.bottomInset = bottomInset
            self.leadingInset = leadingInset
            self.trailingInset = trailingInset
            self.cornerRadius = cornerRadius
            self.color = color
        }
    }

    struct CompactGroupBarSpan {
        let firstRow: Int
        let lastRow: Int
        let topOffset: CGFloat
        let bottomInset: CGFloat
        let color: NSColor
    }

    enum RowItem {
        case hostDivider(id: String, host: String, topGap: CGFloat)
        case groupHeader(
            group: TabGroup,
            branch: String?,
            isSubGroup: Bool,
            isCollapsed: Bool,
            containsSelectedVisual: Bool,
            topGap: CGFloat,
            insets: RowInsets
        )
        case tab(
            tab: WindowTabsModel.Tab,
            groupColor: NSColor?,
            shortcutHint: String?,
            isIndented: Bool,
            isSubGroup: Bool,
            isSelectedVisual: Bool,
            insets: RowInsets
        )
        case compactTab(
            tab: WindowTabsModel.Tab,
            groupColor: NSColor?,
            shortcutHint: String?,
            isSubGroup: Bool,
            isSelectedVisual: Bool,
            topGap: CGFloat,
            bottomGap: CGFloat
        )

        var rowHeight: CGFloat {
            switch self {
            case .hostDivider(_, _, let topGap):
                return topGap + AppKitTabRailMetrics.dividerHeight
            case .groupHeader(_, _, let isSubGroup, _, _, let topGap, let insets):
                let headerH = isSubGroup
                    ? AppKitTabRailMetrics.subGroupHeaderHeight
                    : AppKitTabRailMetrics.groupHeaderHeight
                return topGap + insets.top + headerH + insets.bottom
            case .tab(_, _, _, _, _, _, let insets):
                return insets.top + AppKitTabRailMetrics.rowHeight + insets.bottom
            case .compactTab(_, _, _, let isSubGroup, _, let topGap, let bottomGap):
                let tile: CGFloat = isSubGroup ? 28 : TabRailCompactMetrics.tileSize
                return topGap + tile + bottomGap
            }
        }

        enum RowIdentity: Hashable {
            case hostDivider(String)
            case groupHeader(id: String, isSubGroup: Bool)
            case tab(ObjectIdentifier)
            case compactTab(ObjectIdentifier)
        }

        var identity: RowIdentity {
            switch self {
            case .hostDivider(let id, _, _):
                return .hostDivider(id)
            case .groupHeader(let group, _, let isSubGroup, _, _, _, _):
                return .groupHeader(id: group.id, isSubGroup: isSubGroup)
            case .tab(let tab, _, _, _, _, _, _):
                return .tab(tab.id)
            case .compactTab(let tab, _, _, _, _, _, _):
                return .compactTab(tab.id)
            }
        }

        var tabID: WindowTabsModel.Tab.ID? {
            switch self {
            case .tab(let tab, _, _, _, _, _, _), .compactTab(let tab, _, _, _, _, _, _):
                return tab.id
            case .hostDivider, .groupHeader:
                return nil
            }
        }
    }

    let model: WindowTabsModel
    private weak var ghostty: Ghostty.App?

    private var topInset: CGFloat = 0
    private var isExpanded: Bool = LeftSidebarVisibility.shared.isExpanded

    /// Flattened virtualized rows currently displayed by `tableView`.
    private(set) var rows: [RowItem] = []
    private var lastNonSelectionFingerprint: [NonSelectionTabKey] = []
    private var lastAutoGroup: Bool = verticalTabRailAutoGroupEnabled()
    private var lastIsExpanded: Bool = LeftSidebarVisibility.shared.isExpanded
    private var lastPresentingAdeckDaemon: Bool = false

    /// Instrumentation counters for automated verification of reload avoidance.
    private(set) var fullReloadCount: Int = 0
    private(set) var inPlaceRowUpdateCount: Int = 0
    private(set) var structuralDiffUpdateCount: Int = 0
    private(set) var selectionOnlyUpdateCount: Int = 0
    var tableViewRowCount: Int { tableView.numberOfRows }
    var adeckDaemonHeaderFrame: CGRect { adeckDaemonHeaderHost?.frame ?? .zero }
    var adeckDaemonScrollViewFrame: CGRect { adeckDaemonScrollView.frame }
    var adeckDaemonDividerFrame: CGRect { adeckDaemonDivider.frame }
    var adeckDaemonSectionTotalHeight: CGFloat { lastResolvedBotsSectionHeight }
    var adeckDaemonScrollElasticityForTesting: NSScrollView.Elasticity {
        adeckDaemonScrollView.verticalScrollElasticity
    }
    var projectsHeaderFrame: CGRect { projectsHeaderView.frame }
    var adeckDaemonHostViewForTesting: NSView? { adeckDaemonSectionHost }
    var treeGuideSpansForTesting: [TreeGuideSpan] { tableView.treeGuideSpans }
    var treeGuideLineWidthForTesting: CGFloat { tableView.treeGuideLineWidth }
    var projectsShortcutBadgeTextForTesting: String { projectsShortcutBadge.shortcut }
    var displayStorageKeyOverrideForTesting: String? {
        didSet {
            if displayStorageKeyOverrideForTesting != oldValue {
                needsLayout = true
            }
        }
    }

    // Static zero-state SwiftUI backdrop matching original `VerticalTabRail`
    // (`.ultraThinMaterial` over `LinearGradient([accent 0.035, .underPageBackgroundColor])`).
    private let backdropHostView = NSHostingView(rootView: RailStaticBackdropView())

    // Projects section header (shown only when AdeckDaemon is enabled & expanded, matching SwiftUI).
    private let projectsHeaderView = ProjectsHeaderNSView(frame: .zero)
    private let projectsIconView = NSImageView(frame: .zero)
    private let projectsLabel = NSTextField(labelWithString: String(localized: "Projects"))
    private let projectsCountPill = NSView(frame: .zero)
    private let projectsCountLabel = NSTextField(labelWithString: "")
    private let projectsShortcutBadge = AppKitShortcutKeycapView(style: .inline)

    // Scrollable table area
    private let scrollView = NSScrollView(frame: .zero)
    private let tableView = RailTableView(frame: .zero)
    private let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("RailMainColumn"))

    // Optional AdeckDaemon SwiftUI sections hosted only when AdeckDaemon feature is enabled.
    private let adeckDaemonState = RailAdeckDaemonEmbedState()
    private var adeckDaemonHeaderHost: RailAutoSizingHostingView<RailAdeckDaemonHeaderWrapper>?
    private let adeckDaemonScrollView = NSScrollView(frame: .zero)
    private let adeckDaemonDocumentView = FlippedRailContainerView(frame: .zero)
    private var adeckDaemonSectionHost: RailAutoSizingHostingView<RailAdeckDaemonBotsListWrapper>?
    private var adeckDaemonCompactHost: RailAutoSizingHostingView<RailAdeckDaemonCompactWrapper>?
    private var adeckDaemonHistoryHost: NSHostingView<RailAdeckDaemonHistoryWrapper>?
    private let adeckDaemonDivider = RailHorizontalResizeDividerNSView(frame: .zero)
    private var isPerformingLayout = false
    private var lastAdeckDaemonHeaderHeight: CGFloat = 0
    private var lastAdeckDaemonFittingHeight: CGFloat = 0
    private var lastResolvedBotsSectionHeight: CGFloat = 0
    private var lastBotsSectionBounds = AdeckDaemonBotsSectionLayout.Bounds(
        minHeight: 120,
        maxHeight: 400,
        allCollapsedHeight: 120,
        defaultHeight: 300
    )
    private var dragStartBotsSectionHeight: CGFloat?
    private var liveDraggedBotsSectionHeight: CGFloat?
    private var didMoveDuringBotsDrag = false
    private let adeckDaemonStreamToken = "vertical-tab-rail-\(UUID().uuidString)"
    private var isAdeckDaemonStreamAcquired = false

    // Bottom reclaimed-tabs status bar (shown when hibernatedTabCount > 0 in expanded mode).
    private let reclaimedDivider = NSView(frame: .zero)
    private let reclaimedBarView = NSView(frame: .zero)
    private let reclaimedIconView = NSImageView(frame: .zero)
    private let reclaimedCountLabel = NSTextField(labelWithString: "")
    private let wakeAllButton = RailCapsuleButton(frame: .zero)

    // Bottom "+ New Agent" / "+ New Tab" footer (expanded dual buttons / compact icon stack).
    private let footerDivider = NSView(frame: .zero)
    private let footerContainerView = NSView(frame: .zero)
    private let newAgentFooterButton = RailNewTabFooterButton(
        symbolName: "sparkles",
        title: String(localized: "New Agent"),
        accentTinted: true
    )
    private let newTabFooterButton = RailNewTabFooterButton(
        symbolName: "plus",
        title: String(localized: "New Tab")
    )
    private let compactNewAgentButton = NSButton(frame: .zero)
    private let compactNewTabButton = NSButton(frame: .zero)
    private let compactNewAgentShortcutBadge = AppKitShortcutKeycapView(style: .accent)
    private let compactNewTabShortcutBadge = AppKitShortcutKeycapView(style: .compactOverlay)

    private var hoveredRow: Int = -1
    private var hoveredTabID: ObjectIdentifier?
    private let gitBranchSubscriberID = UUID()
    private var lastBranchPathsKey: String = ""
    private let spinnerConsumerID = UUID()
    private var isConsumingSpinnerClock = false

    // Structured group topology cached during `buildGroupedRows` for 120Hz live drag reordering.
    private var currentSections: [HostSection] = []
    private var directTabRowsByGroupID: [String: [Int]] = [:]
    private var rowRangeByGroupID: [String: ClosedRange<Int>] = [:]
    private var cardSpanByGroupID: [String: GroupCardSpan] = [:]
    private var treeGuideSpanByGroupID: [String: TreeGuideSpan] = [:]
    private var liveDragSession: LiveDragSession?

    private var cancellables: Set<AnyCancellable> = []
    private var defaultsObserver: NSObjectProtocol?
    private var windowResignKeyObserver: NSObjectProtocol?
    private var windowScreenObserver: NSObjectProtocol?
    private var screenParamsObserver: NSObjectProtocol?
    private var hasCommandKeyMonitorLease = false

    private struct NonSelectionTabKey: Equatable {
        let id: ObjectIdentifier
        let title: String
        let surfaceTitles: [WindowTabsModel.Tab.SurfaceTitle]
        let hasBell: Bool
        let hasUnseenAgentCompletion: Bool
        let hasAgentAttention: Bool
        let tabColor: TerminalTabColor
        let pwd: String?
        let hasDeferredSurfaces: Bool
        let isHibernated: Bool
        let sshConnectionState: SSHConnectionState
        let remotePromptDirectory: String?
        let agentSessionTitle: String?
        let agentExecutionStatus: AgentTabExecutionStatus?
        let agentSource: String?
        let isVisualAgent: Bool

        init(_ tab: WindowTabsModel.Tab) {
            self.id = tab.id
            self.title = tab.title
            self.surfaceTitles = tab.surfaceTitles
            self.hasBell = tab.hasBell
            self.hasUnseenAgentCompletion = tab.hasUnseenAgentCompletion
            self.hasAgentAttention = tab.hasAgentAttention
            self.tabColor = tab.tabColor
            self.pwd = tab.pwd
            self.hasDeferredSurfaces = tab.hasDeferredSurfaces
            self.isHibernated = tab.isHibernated
            self.sshConnectionState = tab.sshConnectionState
            self.remotePromptDirectory = tab.remotePromptDirectory
            self.agentSessionTitle = tab.agentSessionTitle
            self.agentExecutionStatus = tab.agentExecutionStatus
            self.agentSource = tab.agentSource
            self.isVisualAgent = tab.isVisualAgent
        }
    }

    init(model: WindowTabsModel, ghostty: Ghostty.App?) {
        self.model = model
        self.ghostty = ghostty
        super.init(frame: .zero)

        wantsLayer = true
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .vertical)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        setupBackground()
        setupAdeckDaemonScrollContainer()
        setupProjectsHeader()
        setupTableView()
        setupFooter()
        setupAdeckDaemonDivider()
        hasCommandKeyMonitorLease = true
        CommandKeyMonitor.shared.acquire()
        setupObservers()
        syncAdeckDaemonContainers()
        rebuildRows(forceReload: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
        if let windowResignKeyObserver {
            NotificationCenter.default.removeObserver(windowResignKeyObserver)
        }
        if let windowScreenObserver {
            NotificationCenter.default.removeObserver(windowScreenObserver)
        }
        if let screenParamsObserver {
            NotificationCenter.default.removeObserver(screenParamsObserver)
        }
        let subID = gitBranchSubscriberID
        let spinID = spinnerConsumerID
        let streamToken = adeckDaemonStreamToken
        let shouldReleaseSpinner = isConsumingSpinnerClock
        let shouldReleaseMonitor = hasCommandKeyMonitorLease
        let shouldReleaseStream = isAdeckDaemonStreamAcquired
        Task { @MainActor in
            GitBranchObserver.shared.removeSubscriber(subID)
            if shouldReleaseSpinner {
                AgentStatusSpinnerClock.shared.removeConsumer(spinID)
            }
            if shouldReleaseMonitor {
                CommandKeyMonitor.shared.release()
            }
            if shouldReleaseStream {
                AdeckDaemonStore.shared.releaseEventStream(token: streamToken)
            }
        }
    }

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
    }

    func configure(topInset: CGFloat, isExpanded: Bool, anchorWindow: NSWindow?) {
        var needsRelayout = false
        if self.topInset != topInset {
            self.topInset = topInset
            needsRelayout = true
        }
        let expandedChanged = self.isExpanded != isExpanded
        if expandedChanged {
            self.isExpanded = isExpanded
            needsRelayout = true
        }
        if adeckDaemonState.anchorWindow !== anchorWindow {
            adeckDaemonState.anchorWindow = anchorWindow
        }
        syncAdeckDaemonContainers()
        if expandedChanged {
            rebuildRows(forceReload: true)
        } else {
            applyModelUpdate(model.tabs)
        }
        if needsRelayout {
            needsLayout = true
        }
    }

    func teardown() {
        cancelLiveDragIfNeeded()
        cancellables.removeAll()
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
            self.defaultsObserver = nil
        }
        if let windowResignKeyObserver {
            NotificationCenter.default.removeObserver(windowResignKeyObserver)
            self.windowResignKeyObserver = nil
        }
        if let windowScreenObserver {
            NotificationCenter.default.removeObserver(windowScreenObserver)
            self.windowScreenObserver = nil
        }
        if let screenParamsObserver {
            NotificationCenter.default.removeObserver(screenParamsObserver)
            self.screenParamsObserver = nil
        }
        if hasCommandKeyMonitorLease {
            hasCommandKeyMonitorLease = false
            CommandKeyMonitor.shared.release()
        }
        if isConsumingSpinnerClock {
            isConsumingSpinnerClock = false
            AgentStatusSpinnerClock.shared.removeConsumer(spinnerConsumerID)
        }
        if isAdeckDaemonStreamAcquired {
            isAdeckDaemonStreamAcquired = false
            AdeckDaemonStore.shared.releaseEventStream(token: adeckDaemonStreamToken)
        }
        GitBranchObserver.shared.removeSubscriber(gitBranchSubscriberID)
        if let hoveredTabID {
            TabHoverDetailController.shared.endHover(for: hoveredTabID)
            self.hoveredTabID = nil
        }
        adeckDaemonHeaderHost?.removeFromSuperview()
        adeckDaemonHeaderHost = nil
        adeckDaemonSectionHost?.removeFromSuperview()
        adeckDaemonSectionHost = nil
        adeckDaemonScrollView.isHidden = true
        adeckDaemonCompactHost?.removeFromSuperview()
        adeckDaemonCompactHost = nil
        adeckDaemonHistoryHost?.removeFromSuperview()
        adeckDaemonHistoryHost = nil
    }

    // MARK: - Setup

    private func setupBackground() {
        backdropHostView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        backdropHostView.setContentHuggingPriority(.defaultLow, for: .vertical)
        backdropHostView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        backdropHostView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        addSubview(backdropHostView)
    }

    private func setupAdeckDaemonScrollContainer() {
        adeckDaemonDocumentView.wantsLayer = true
        adeckDaemonDocumentView.clipsToBounds = false
        adeckDaemonDocumentView.layer?.masksToBounds = false
        adeckDaemonScrollView.documentView = adeckDaemonDocumentView
        adeckDaemonScrollView.hasVerticalScroller = true
        adeckDaemonScrollView.hasHorizontalScroller = false
        adeckDaemonScrollView.autohidesScrollers = true
        adeckDaemonScrollView.drawsBackground = false
        adeckDaemonScrollView.automaticallyAdjustsContentInsets = false
        adeckDaemonScrollView.scrollerStyle = .overlay
        adeckDaemonScrollView.isHidden = true
        addSubview(adeckDaemonScrollView)
    }

    private func setupProjectsHeader() {
        projectsHeaderView.wantsLayer = true
        projectsHeaderView.menuProvider = { [weak self] in
            guard let self else { return nil }
            return AdeckDaemonSessionContextMenu.makeProjectsHeaderMenu(
                model: self.model,
                anchorWindow: self.model.anchorWindow,
                railStore: AdeckDaemonRailWorkspaceStore.shared
            )
        }
        addSubview(projectsHeaderView)

        projectsIconView.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        projectsIconView.symbolConfiguration = .init(pointSize: 10.5, weight: .semibold)
        projectsIconView.contentTintColor = .secondaryLabelColor
        projectsIconView.imageScaling = .scaleProportionallyDown
        projectsHeaderView.addSubview(projectsIconView)

        projectsLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        projectsLabel.textColor = .secondaryLabelColor
        projectsLabel.lineBreakMode = .byTruncatingTail
        projectsHeaderView.addSubview(projectsLabel)

        projectsCountPill.wantsLayer = true
        projectsCountPill.layer?.cornerCurve = .continuous
        projectsHeaderView.addSubview(projectsCountPill)

        projectsCountLabel.font = .monospacedSystemFont(ofSize: 10, weight: .semibold)
        projectsCountLabel.textColor = .secondaryLabelColor
        projectsCountLabel.alignment = .center
        projectsCountPill.addSubview(projectsCountLabel)

        projectsHeaderView.addSubview(projectsShortcutBadge)
    }

    private func setupAdeckDaemonDivider() {
        adeckDaemonDivider.isHidden = true
        adeckDaemonDivider.onDragStateChange = { [weak self] dragging in
            self?.handleBotsDividerDragStateChanged(dragging)
        }
        adeckDaemonDivider.onDragDeltaY = { [weak self] deltaY in
            self?.handleBotsDividerDrag(deltaY: deltaY)
        }
        adeckDaemonDivider.onDoubleClick = { [weak self] in
            self?.handleBotsDividerDoubleClick()
        }
        addSubview(adeckDaemonDivider)
    }

    private func setupTableView() {
        tableColumn.minWidth = 1
        tableColumn.maxWidth = 10_000
        tableColumn.resizingMask = .autoresizingMask
        tableView.addTableColumn(tableColumn)
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.style = .plain
        tableView.focusRingType = .none
        tableView.refusesFirstResponder = true
        tableView.rowSizeStyle = .custom
        tableView.treeGuideLineWidth = CGFloat(SidebarAppearanceSettings.treeGuideWidth())
        tableView.dataSource = self
        tableView.delegate = self
        tableView.registerForDraggedTypes([NSPasteboard.PasteboardType(UTType.ghosttySurfaceId.identifier)])
        tableView.setDraggingSourceOperationMask(.move, forLocal: true)
        tableView.menuProvider = { [weak self] row in
            self?.contextMenu(forRow: row)
        }
        tableView.isTabRow = { [weak self] row in
            guard let self, self.rows.indices.contains(row) else { return false }
            switch self.rows[row] {
            case .tab, .compactTab:
                return true
            case .hostDivider, .groupHeader:
                return false
            }
        }
        tableView.onRowClicked = { [weak self] row in
            self?.handleRowClick(row)
        }
        tableView.canStartLiveDrag = { [weak self] row in
            self?.canStartLiveDrag(atRow: row) ?? false
        }
        tableView.onBeginLiveDrag = { [weak self] row, startPoint in
            self?.beginLiveDrag(atRow: row, startPoint: startPoint) ?? false
        }
        tableView.onUpdateLiveDrag = { [weak self] cursorY, translationY in
            self?.updateLiveDrag(cursorY: cursorY, translationY: translationY)
        }
        tableView.onEndLiveDrag = { [weak self] commit in
            self?.finishLiveDrag(commit: commit)
        }
        tableView.onMouseMovedInTable = { [weak self] point in
            guard let self, self.liveDragSession == nil else { return }
            guard self.tableView.visibleRect.contains(point) else {
                self.updateHoveredRow(-1)
                return
            }
            self.updateHoveredRow(self.tableView.row(at: point))
        }
        tableView.onMouseExitedTable = { [weak self] in
            guard let self, self.liveDragSession == nil else { return }
            self.updateHoveredRow(-1)
        }

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.scrollerStyle = .overlay
        scrollView.contentInsets = NSEdgeInsets(
            top: AppKitTabRailMetrics.groupTopPadding,
            left: 0,
            bottom: 8,
            right: 0
        )
        addSubview(scrollView)
    }

    private func setupFooter() {
        reclaimedDivider.wantsLayer = true
        reclaimedDivider.isHidden = true
        addSubview(reclaimedDivider)

        reclaimedBarView.wantsLayer = true
        reclaimedBarView.isHidden = true
        addSubview(reclaimedBarView)

        reclaimedIconView.image = NSImage(systemSymbolName: "moon.zzz.fill", accessibilityDescription: nil)
        reclaimedIconView.symbolConfiguration = .init(pointSize: 9.5, weight: .medium)
        reclaimedIconView.contentTintColor = .systemIndigo
        reclaimedIconView.toolTip = String(localized: "Idle Agent tabs sleeping with resources reclaimed")
        reclaimedBarView.addSubview(reclaimedIconView)

        reclaimedCountLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        reclaimedCountLabel.textColor = .systemIndigo
        reclaimedBarView.addSubview(reclaimedCountLabel)

        wakeAllButton.configure(title: String(localized: "Wake All"), tint: .systemIndigo)
        wakeAllButton.toolTip = String(localized: "Wake all sleeping Agent tabs in this window")
        wakeAllButton.onClick = { [weak self] in
            self?.handleWakeHibernated(nil)
        }
        reclaimedBarView.addSubview(wakeAllButton)

        footerDivider.wantsLayer = true
        addSubview(footerDivider)

        footerContainerView.wantsLayer = true
        addSubview(footerContainerView)

        newAgentFooterButton.onClick = { [weak self] in
            self?.handleNewVisualAgent(nil)
        }
        newAgentFooterButton.setAccessibilityIdentifier("vertical-rail-new-agent-button")
        footerContainerView.addSubview(newAgentFooterButton)

        newTabFooterButton.onClick = { [weak self] in
            self?.handleNewTab(nil)
        }
        newTabFooterButton.setAccessibilityIdentifier("vertical-rail-new-tab-button")
        footerContainerView.addSubview(newTabFooterButton)

        compactNewAgentButton.bezelStyle = .inline
        compactNewAgentButton.isBordered = false
        compactNewAgentButton.refusesFirstResponder = true
        compactNewAgentButton.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: String(localized: "New Agent Session"))
        compactNewAgentButton.symbolConfiguration = .init(pointSize: TabRailCompactMetrics.newTabIconSize, weight: .semibold)
        compactNewAgentButton.contentTintColor = AdeckHighlight.nsForeground
        compactNewAgentButton.target = self
        compactNewAgentButton.action = #selector(handleNewVisualAgent(_:))
        compactNewAgentButton.isHidden = true
        footerContainerView.addSubview(compactNewAgentButton)

        compactNewTabButton.bezelStyle = .inline
        compactNewTabButton.isBordered = false
        compactNewTabButton.refusesFirstResponder = true
        compactNewTabButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: String(localized: "New Tab"))
        compactNewTabButton.symbolConfiguration = .init(pointSize: TabRailCompactMetrics.newTabIconSize, weight: .semibold)
        compactNewTabButton.contentTintColor = .secondaryLabelColor
        compactNewTabButton.target = self
        compactNewTabButton.action = #selector(handleNewTab(_:))
        compactNewTabButton.isHidden = true
        footerContainerView.addSubview(compactNewTabButton)

        footerContainerView.addSubview(compactNewAgentShortcutBadge)
        footerContainerView.addSubview(compactNewTabShortcutBadge)

        refreshActionShortcutTooltips()
        updateDividerColors()
    }

    private func refreshActionShortcutTooltips() {
        let newAgentTooltip = ShortcutTooltipFormatter.tooltip(
            String(localized: "New Agent Session"),
            shortcut: "⌥⌘T"
        )
        let newTabTooltip = ShortcutTooltipFormatter.tooltip(
            String(localized: "New Tab"),
            ghosttyAction: "new_tab",
            fallback: "⌘T"
        )
        newAgentFooterButton.toolTip = newAgentTooltip
        compactNewAgentButton.toolTip = newAgentTooltip
        newTabFooterButton.toolTip = newTabTooltip
        compactNewTabButton.toolTip = newTabTooltip
    }

    private func setupObservers() {
        model.$tabs
            .sink { [weak self] updatedTabs in
                self?.applyModelUpdate(updatedTabs)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .ghosttyConfigDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshActionShortcutTooltips()
                self?.updateVisibleShortcutBadges()
            }
            .store(in: &cancellables)

        GitBranchObserver.shared.$branchesByPath
            .sink { [weak self] branches in
                self?.updateVisibleGroupBranches(branchesByPath: branches)
            }
            .store(in: &cancellables)

        TabGroupCustomizationStore.shared.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.rebuildRows(forceReload: true)
                }
            }
            .store(in: &cancellables)

        TabGroupCollapseStore.shared.$collapsedGroupIDs
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.rebuildRows(forceReload: true)
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: SidebarAppearanceSettings.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshTreeGuideLineWidth()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: AdeckSettingsRegistry.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshTreeGuideLineWidth()
            }
            .store(in: &cancellables)

        CommandKeyMonitor.shared.$isCommandHeld
            .removeDuplicates()
            .sink { [weak self] isHeld in
                self?.updateVisibleShortcutBadges(isCommandHeldOverride: isHeld)
            }
            .store(in: &cancellables)

        CommandKeyMonitor.shared.$activeKeyScope
            .removeDuplicates()
            .sink { [weak self] scope in
                self?.updateVisibleShortcutBadges(activeKeyScopeOverride: scope)
            }
            .store(in: &cancellables)

        ExperimentalFeaturesSettings.shared.$adeckDaemonEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                self?.syncAdeckDaemonContainers(adeckDaemonEnabledOverride: enabled)
                self?.rebuildRows(forceReload: true, adeckDaemonEnabledOverride: enabled)
                self?.needsLayout = true
            }
            .store(in: &cancellables)

        AdeckDaemonRailWorkspaceStore.shared.$presentedConversationByScope
            .sink { [weak self] presentedByScope in
                guard let self else { return }
                let presenting = self.isPresentingAdeckDaemon(presentedByScopeOverride: presentedByScope)
                if presenting {
                    self.updateHoveredRow(-1)
                }
                self.applyModelUpdate(self.model.tabs, presentedByScopeOverride: presentedByScope)
                self.needsLayout = true
            }
            .store(in: &cancellables)

        AdeckDaemonRailWorkspaceStore.shared.$showingHistoryPageByScope
            .sink { [weak self] showingByScope in
                guard let self else { return }
                self.syncAdeckDaemonContainers(showingHistoryByScopeOverride: showingByScope)
                self.needsLayout = true
            }
            .store(in: &cancellables)

        AdeckDaemonRailWorkspaceStore.shared.$expandedBotIDs
            .sink { [weak self] _ in
                // `$expandedBotIDs` emits in `willSet` before the new value is stored.
                // Mark only the inner list host dirty so AppKit lays it out with the
                // updated SwiftUI state in the same CoreAnimation frame, then `onPostLayout`
                // resizes the scroll document synchronously without touching Projects.
                self?.adeckDaemonSectionHost?.needsLayout = true
            }
            .store(in: &cancellables)

        AdeckDaemonRailWorkspaceStore.shared.$botsSectionHeightByDisplay
            .sink { [weak self] _ in
                guard let self, self.liveDraggedBotsSectionHeight == nil else { return }
                self.needsLayout = true
            }
            .store(in: &cancellables)

        AdeckDaemonStore.shared.$bots
            .sink { [weak self] _ in
                self?.needsLayout = true
            }
            .store(in: &cancellables)

        windowResignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let resignedWindow = note.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                guard let self, self.window === resignedWindow else { return }
                self.updateHoveredRow(-1)
            }
        }

        windowScreenObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let changedWindow = note.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                guard let self,
                      changedWindow === self.window || changedWindow === self.model.anchorWindow
                else { return }
                self.liveDraggedBotsSectionHeight = nil
                self.dragStartBotsSectionHeight = nil
                self.didMoveDuringBotsDrag = false
                self.needsLayout = true
            }
        }

        screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.needsLayout = true
            }
        }

        AgentStatusSpinnerClock.shared.$frameIndex
            .dropFirst()
            .sink { [weak self] frameIndex in
                self?.updateVisibleWorkingSpinnerFrames(frameIndex)
            }
            .store(in: &cancellables)

        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let currentAutoGroup = verticalTabRailAutoGroupEnabled()
                if currentAutoGroup != self.lastAutoGroup {
                    self.rebuildRows(forceReload: true)
                }
            }
        }
    }

    // MARK: - AdeckDaemon Top Section

    private var isAdeckDaemonEnabled: Bool {
        ExperimentalFeaturesSettings.shared.adeckDaemonEnabled
    }

    private func isPresentingAdeckDaemon(
        adeckDaemonEnabledOverride: Bool? = nil,
        presentedByScopeOverride: [String: String]? = nil
    ) -> Bool {
        let enabled = adeckDaemonEnabledOverride ?? isAdeckDaemonEnabled
        guard enabled else { return false }
        if let presentedByScopeOverride {
            return AdeckDaemonRailWorkspaceStore.shared.presentedConversationID(
                for: model.anchorWindow,
                in: presentedByScopeOverride
            ) != nil
        }
        return AdeckDaemonRailWorkspaceStore.shared.isPresentingAdeckDaemon(for: model.anchorWindow)
    }

    private func isShowingAdeckDaemonHistory(
        adeckDaemonEnabledOverride: Bool? = nil,
        showingHistoryByScopeOverride: [String: Bool]? = nil
    ) -> Bool {
        let enabled = adeckDaemonEnabledOverride ?? isAdeckDaemonEnabled
        guard enabled && isExpanded else { return false }
        if let showingHistoryByScopeOverride {
            return AdeckDaemonRailWorkspaceStore.shared.isShowingHistoryPage(
                for: model.anchorWindow,
                in: showingHistoryByScopeOverride
            )
        }
        return AdeckDaemonRailWorkspaceStore.shared.isShowingHistoryPage(for: model.anchorWindow)
    }

    private func syncAdeckDaemonLifecycle(enabled: Bool) {
        if enabled {
            if !isAdeckDaemonStreamAcquired {
                isAdeckDaemonStreamAcquired = true
                AdeckDaemonStore.shared.acquireEventStream(token: adeckDaemonStreamToken)
                AdeckDaemonStore.shared.preloadLocalSessionsIfNeeded()
                AdeckDaemonStore.shared.refreshBots()
                AdeckDaemonStore.shared.refreshDaemonChannels()
                AdeckDaemonStore.shared.refreshDispatches()
                AdeckDaemonStore.shared.refreshAttentions()
            }
        } else if isAdeckDaemonStreamAcquired {
            isAdeckDaemonStreamAcquired = false
            AdeckDaemonStore.shared.releaseEventStream(token: adeckDaemonStreamToken)
        }
    }

    private var activeDisplayKey: String {
        if let overrideKey = displayStorageKeyOverrideForTesting {
            return overrideKey
        }
        let targetScreen = window?.screen ?? model.anchorWindow?.screen ?? NSScreen.main
        return AdeckDaemonRailWorkspaceStore.displayStorageKey(for: targetScreen)
    }

    private func handleBotsDividerDragStateChanged(_ dragging: Bool) {
        if dragging {
            dragStartBotsSectionHeight = lastResolvedBotsSectionHeight
            liveDraggedBotsSectionHeight = lastResolvedBotsSectionHeight
            didMoveDuringBotsDrag = false
        } else {
            let finalHeight = liveDraggedBotsSectionHeight
            let moved = didMoveDuringBotsDrag
            dragStartBotsSectionHeight = nil
            liveDraggedBotsSectionHeight = nil
            didMoveDuringBotsDrag = false
            if moved, let finalHeight {
                AdeckDaemonRailWorkspaceStore.shared.setBotsSectionHeight(
                    finalHeight,
                    forDisplayKey: activeDisplayKey
                )
            }
        }
    }

    private func handleBotsDividerDrag(deltaY: CGFloat) {
        guard let startHeight = dragStartBotsSectionHeight else { return }
        let clamped = min(
            max(startHeight + deltaY, lastBotsSectionBounds.minHeight),
            lastBotsSectionBounds.maxHeight
        )
        if abs(deltaY) > 0.25 {
            didMoveDuringBotsDrag = true
        }
        if let current = liveDraggedBotsSectionHeight, abs(current - clamped) < 0.25 {
            return
        }
        liveDraggedBotsSectionHeight = clamped
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layout()
        CATransaction.commit()
    }

    private func handleBotsDividerDoubleClick() {
        let targetHeight = AdeckDaemonBotsSectionLayout.doubleClickTargetHeight(
            currentHeight: lastResolvedBotsSectionHeight,
            bounds: lastBotsSectionBounds
        )
        liveDraggedBotsSectionHeight = nil
        dragStartBotsSectionHeight = nil
        didMoveDuringBotsDrag = false
        AdeckDaemonRailWorkspaceStore.shared.setBotsSectionHeight(
            targetHeight,
            forDisplayKey: activeDisplayKey
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layout()
        CATransaction.commit()
    }

    /// Test helper to exercise the exact live drag lifecycle without synthesizing NSEvents.
    func simulateBotsDividerDrag(deltaY: CGFloat) {
        handleBotsDividerDragStateChanged(true)
        handleBotsDividerDrag(deltaY: deltaY)
        handleBotsDividerDragStateChanged(false)
    }

    /// Test helper to exercise double-clicking the Bots/Projects divider.
    func simulateBotsDividerDoubleClick() {
        handleBotsDividerDoubleClick()
    }

    private func handleAdeckDaemonHeaderIntrinsicSizeChanged() {
        guard !isPerformingLayout else { return }
        if adeckDaemonHeaderHost?.isInLayout == true {
            return
        }
        needsLayout = true
    }

    private func handleAdeckDaemonHeaderDidLayout() {
        guard !isPerformingLayout else { return }
        let w = bounds.width
        guard w > 0 else {
            needsLayout = true
            return
        }
        let measured = measureAdeckDaemonHeaderHeight(forWidth: w, layoutHost: false)
        guard abs(measured - lastAdeckDaemonHeaderHeight) > 0.5 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layout()
        CATransaction.commit()
    }

    private func handleAdeckDaemonIntrinsicSizeChanged() {
        guard !isPerformingLayout else { return }
        if adeckDaemonSectionHost?.isInLayout == true || adeckDaemonCompactHost?.isInLayout == true {
            // Defer to `handleAdeckDaemonHostDidLayout` which runs synchronously
            // immediately after `NSHostingView.layout()` finishes (same frame, no re-entrancy).
            return
        }
        if !adeckDaemonScrollView.isHidden, let saHost = adeckDaemonSectionHost {
            saHost.needsLayout = true
        } else {
            needsLayout = true
        }
    }

    private func handleAdeckDaemonHostDidLayout() {
        guard !isPerformingLayout else { return }
        let w = bounds.width
        guard w > 0 else {
            needsLayout = true
            return
        }
        if !adeckDaemonScrollView.isHidden, adeckDaemonSectionHost != nil {
            let measured = measureAdeckDaemonListHeight(forWidth: w, layoutHost: false)
            guard abs(measured - lastAdeckDaemonFittingHeight) > 0.5 else { return }
            // Update only the inner scroll document in the exact same CoreAnimation frame;
            // the outer Bots/Projects split height stays fixed so Projects never jumps.
            isPerformingLayout = true
            defer { isPerformingLayout = false }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            syncAdeckDaemonListDocumentLayout(
                width: w,
                visibleHeight: adeckDaemonScrollView.frame.height,
                layoutHost: false
            )
            CATransaction.commit()
            return
        }
        let measured = measureAdeckDaemonCompactHeight(forWidth: w, layoutHost: false)
        guard abs(measured - lastAdeckDaemonFittingHeight) > 0.5 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layout()
        CATransaction.commit()
    }

    private func measureAdeckDaemonHeaderHeight(forWidth width: CGFloat, layoutHost: Bool = true) -> CGFloat {
        let targetWidth = max(1, width)
        if abs(adeckDaemonState.railWidth - targetWidth) > 0.5 {
            adeckDaemonState.railWidth = targetWidth
        }
        guard let headerHost = adeckDaemonHeaderHost, !headerHost.isHidden else { return 0 }
        if abs(headerHost.frame.width - targetWidth) > 0.5 {
            headerHost.frame.size.width = targetWidth
        }
        if layoutHost {
            headerHost.layoutSubtreeIfNeeded()
        }
        return ceil(headerHost.fittingSize.height)
    }

    private func measureAdeckDaemonListHeight(forWidth width: CGFloat, layoutHost: Bool = true) -> CGFloat {
        let targetWidth = max(1, width)
        if abs(adeckDaemonState.railWidth - targetWidth) > 0.5 {
            adeckDaemonState.railWidth = targetWidth
        }
        guard let saHost = adeckDaemonSectionHost, !adeckDaemonScrollView.isHidden else { return 0 }
        if abs(saHost.frame.width - targetWidth) > 0.5 {
            saHost.frame.size.width = targetWidth
        }
        if layoutHost {
            saHost.layoutSubtreeIfNeeded()
        }
        return ceil(saHost.fittingSize.height)
    }

    private func measureAdeckDaemonCompactHeight(forWidth width: CGFloat, layoutHost: Bool = true) -> CGFloat {
        let targetWidth = max(1, width)
        if abs(adeckDaemonState.railWidth - targetWidth) > 0.5 {
            adeckDaemonState.railWidth = targetWidth
        }
        guard let compactHost = adeckDaemonCompactHost, !compactHost.isHidden else { return 0 }
        if abs(compactHost.frame.width - targetWidth) > 0.5 {
            compactHost.frame.size.width = targetWidth
        }
        if layoutHost {
            compactHost.layoutSubtreeIfNeeded()
        }
        return ceil(compactHost.fittingSize.height)
    }

    private func syncAdeckDaemonListDocumentLayout(
        width w: CGFloat,
        visibleHeight scrollVisibleH: CGFloat,
        layoutHost: Bool
    ) {
        guard let saHost = adeckDaemonSectionHost, !adeckDaemonScrollView.isHidden else { return }
        let contentH = measureAdeckDaemonListHeight(forWidth: w, layoutHost: layoutHost)
        lastAdeckDaemonFittingHeight = contentH

        let docH = max(contentH, scrollVisibleH)
        let previousScrollY = adeckDaemonScrollView.contentView.bounds.origin.y

        let targetDocFrame = CGRect(x: 0, y: 0, width: w, height: docH)
        if abs(adeckDaemonDocumentView.frame.width - targetDocFrame.width) > 0.5
            || abs(adeckDaemonDocumentView.frame.height - targetDocFrame.height) > 0.5 {
            adeckDaemonDocumentView.frame = targetDocFrame
        }

        // Pin the SwiftUI list host to its exact natural height at y = 0 inside the
        // flipped document view so `fittingSize` never stretches with trailing blank space.
        let targetHostFrame = CGRect(x: 0, y: 0, width: w, height: max(1, contentH))
        let hostFrameChanged = abs(saHost.frame.width - targetHostFrame.width) > 0.5
            || abs(saHost.frame.height - targetHostFrame.height) > 0.5
        if hostFrameChanged || abs(saHost.frame.origin.y) > 0.5 {
            saHost.frame = targetHostFrame
            saHost.layoutSubtreeIfNeeded()
        }

        // Disable vertical rubber-band bounce when all Bots content fits in the pane.
        let overflows = contentH > scrollVisibleH + 0.5
        let desiredElasticity: NSScrollView.Elasticity = overflows ? .allowed : .none
        if adeckDaemonScrollView.verticalScrollElasticity != desiredElasticity {
            adeckDaemonScrollView.verticalScrollElasticity = desiredElasticity
        }

        let maxScrollY = max(0, docH - scrollVisibleH)
        let clampedScrollY = min(max(0, previousScrollY), maxScrollY)
        if abs(adeckDaemonScrollView.contentView.bounds.origin.y - clampedScrollY) > 0.5 {
            adeckDaemonScrollView.contentView.scroll(to: NSPoint(x: 0, y: clampedScrollY))
            adeckDaemonScrollView.reflectScrolledClipView(adeckDaemonScrollView.contentView)
        }
    }

    private func syncAdeckDaemonContainers(
        adeckDaemonEnabledOverride: Bool? = nil,
        showingHistoryByScopeOverride: [String: Bool]? = nil
    ) {
        let enabled = adeckDaemonEnabledOverride ?? isAdeckDaemonEnabled
        adeckDaemonState.anchorWindow = model.anchorWindow
        adeckDaemonState.ghostty = ghostty
        syncAdeckDaemonLifecycle(enabled: enabled)

        if isShowingAdeckDaemonHistory(
            adeckDaemonEnabledOverride: enabled,
            showingHistoryByScopeOverride: showingHistoryByScopeOverride
        ) {
            if adeckDaemonHistoryHost == nil {
                let host = NSHostingView(rootView: RailAdeckDaemonHistoryWrapper(state: adeckDaemonState))
                addSubview(host)
                adeckDaemonHistoryHost = host
            }
            adeckDaemonHistoryHost?.isHidden = false
            adeckDaemonHeaderHost?.isHidden = true
            adeckDaemonScrollView.isHidden = true
            adeckDaemonCompactHost?.isHidden = true
            adeckDaemonDivider.isHidden = true
            projectsHeaderView.isHidden = true
            scrollView.isHidden = true
            reclaimedDivider.isHidden = true
            reclaimedBarView.isHidden = true
            footerDivider.isHidden = true
            footerContainerView.isHidden = true
            return
        }

        adeckDaemonHistoryHost?.isHidden = true
        scrollView.isHidden = false
        footerDivider.isHidden = false
        footerContainerView.isHidden = false
        newAgentFooterButton.isHidden = !isExpanded
        newTabFooterButton.isHidden = !isExpanded
        compactNewAgentButton.isHidden = isExpanded
        compactNewTabButton.isHidden = isExpanded

        if enabled && isExpanded {
            if adeckDaemonHeaderHost == nil {
                let headerHost = RailAutoSizingHostingView(
                    rootView: RailAdeckDaemonHeaderWrapper(
                        state: adeckDaemonState,
                        onHoverEntered: { [weak self] in
                            self?.updateHoveredRow(-1)
                        }
                    )
                )
                headerHost.onIntrinsicSizeChanged = { [weak self] in
                    self?.handleAdeckDaemonHeaderIntrinsicSizeChanged()
                }
                headerHost.onPostLayout = { [weak self] in
                    self?.handleAdeckDaemonHeaderDidLayout()
                }
                addSubview(headerHost, positioned: .below, relativeTo: adeckDaemonDivider)
                adeckDaemonHeaderHost = headerHost
            }
            adeckDaemonHeaderHost?.isHidden = false
            if adeckDaemonSectionHost == nil {
                let host = RailAutoSizingHostingView(
                    rootView: RailAdeckDaemonBotsListWrapper(
                        state: adeckDaemonState,
                        onHoverEntered: { [weak self] in
                            self?.updateHoveredRow(-1)
                        }
                    )
                )
                host.wantsLayer = true
                host.clipsToBounds = false
                host.layer?.masksToBounds = false
                host.onIntrinsicSizeChanged = { [weak self] in
                    self?.handleAdeckDaemonIntrinsicSizeChanged()
                }
                host.onPostLayout = { [weak self] in
                    self?.handleAdeckDaemonHostDidLayout()
                }
                adeckDaemonDocumentView.addSubview(host)
                adeckDaemonSectionHost = host
            }
            adeckDaemonScrollView.isHidden = false
            adeckDaemonCompactHost?.removeFromSuperview()
            adeckDaemonCompactHost = nil
            adeckDaemonDivider.isInteractive = true
            adeckDaemonDivider.isHidden = false
            projectsHeaderView.isHidden = false
        } else if enabled && !isExpanded {
            adeckDaemonHeaderHost?.removeFromSuperview()
            adeckDaemonHeaderHost = nil
            adeckDaemonSectionHost?.removeFromSuperview()
            adeckDaemonSectionHost = nil
            adeckDaemonScrollView.isHidden = true
            if adeckDaemonCompactHost == nil {
                let host = RailAutoSizingHostingView(rootView: RailAdeckDaemonCompactWrapper(state: adeckDaemonState))
                host.onIntrinsicSizeChanged = { [weak self] in
                    self?.handleAdeckDaemonIntrinsicSizeChanged()
                }
                host.onPostLayout = { [weak self] in
                    self?.handleAdeckDaemonHostDidLayout()
                }
                addSubview(host, positioned: .below, relativeTo: adeckDaemonDivider)
                adeckDaemonCompactHost = host
            }
            adeckDaemonCompactHost?.isHidden = false
            adeckDaemonDivider.isInteractive = false
            adeckDaemonDivider.isHidden = false
            projectsHeaderView.isHidden = true
        } else {
            adeckDaemonHeaderHost?.removeFromSuperview()
            adeckDaemonHeaderHost = nil
            adeckDaemonSectionHost?.removeFromSuperview()
            adeckDaemonSectionHost = nil
            adeckDaemonScrollView.isHidden = true
            adeckDaemonCompactHost?.removeFromSuperview()
            adeckDaemonCompactHost = nil
            adeckDaemonDivider.isInteractive = false
            adeckDaemonDivider.isHidden = true
            projectsHeaderView.isHidden = true
        }

        updateHibernatedBadge(
            for: model.tabs,
            showingHistoryByScopeOverride: showingHistoryByScopeOverride
        )
    }

    // MARK: - Layout & Appearance

    override func layout() {
        isPerformingLayout = true
        defer { isPerformingLayout = false }
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        backdropHostView.frame = bounds

        var y = topInset

        if let historyHost = adeckDaemonHistoryHost, !historyHost.isHidden {
            historyHost.frame = CGRect(x: 0, y: y, width: w, height: max(0, h - y))
            return
        }

        // Bottom footer metrics
        let footerH: CGFloat = isExpanded
            ? 50
            : (TabRailCompactMetrics.tileSize * 2 + 4 + TabRailCompactMetrics.newTabVerticalPadding * 2)
        let reclaimedH: CGFloat = (!reclaimedBarView.isHidden) ? 26 : 0
        let reclaimedDivH: CGFloat = (!reclaimedDivider.isHidden) ? 1 : 0
        let bottomReserved = footerH + 1 + reclaimedH + reclaimedDivH

        if let headerHost = adeckDaemonHeaderHost,
           adeckDaemonSectionHost != nil,
           !adeckDaemonScrollView.isHidden {
            let availableH = max(0, h - y - bottomReserved)
            let headerH = measureAdeckDaemonHeaderHeight(forWidth: w)
            lastAdeckDaemonHeaderHeight = headerH
            let botCount = AdeckDaemonStore.shared.sortedBots.count
            let sectionBounds = AdeckDaemonBotsSectionLayout.computeBounds(
                availableHeight: availableH,
                headerHeight: headerH,
                botCount: botCount
            )
            lastBotsSectionBounds = sectionBounds

            let savedH = AdeckDaemonRailWorkspaceStore.shared.savedBotsSectionHeight(
                forDisplayKey: activeDisplayKey
            )
            let targetTotalH: CGFloat
            if let liveH = liveDraggedBotsSectionHeight {
                targetTotalH = min(max(liveH, sectionBounds.minHeight), sectionBounds.maxHeight)
            } else {
                targetTotalH = AdeckDaemonBotsSectionLayout.resolvedHeight(
                    savedHeight: savedH,
                    bounds: sectionBounds
                )
            }
            lastResolvedBotsSectionHeight = targetTotalH

            let targetHeaderFrame = CGRect(x: 0, y: y, width: w, height: headerH)
            let headerFrameChanged = abs(headerHost.frame.width - targetHeaderFrame.width) > 0.5
                || abs(headerHost.frame.height - targetHeaderFrame.height) > 0.5
                || abs(headerHost.frame.origin.y - targetHeaderFrame.origin.y) > 0.5
            if headerFrameChanged {
                headerHost.frame = targetHeaderFrame
                headerHost.layoutSubtreeIfNeeded()
            }
            y += headerH

            let scrollVisibleH = max(0, targetTotalH - headerH)
            adeckDaemonScrollView.frame = CGRect(x: 0, y: y, width: w, height: scrollVisibleH)
            syncAdeckDaemonListDocumentLayout(
                width: w,
                visibleHeight: scrollVisibleH,
                layoutHost: true
            )
            y += scrollVisibleH

            let hitH = RailHorizontalResizeDividerNSView.hitHeight
            adeckDaemonDivider.isInteractive = true
            adeckDaemonDivider.frame = CGRect(
                x: 0,
                y: y - floor(hitH * 0.5),
                width: w,
                height: hitH
            )
            y += 1
        } else if let compactHost = adeckDaemonCompactHost, !compactHost.isHidden {
            let fitting = measureAdeckDaemonCompactHeight(forWidth: w)
            lastAdeckDaemonFittingHeight = fitting
            let saHeight = min(max(fitting, 38), 160)
            let targetCompactFrame = CGRect(x: 0, y: y, width: w, height: saHeight)
            let compactFrameChanged = abs(compactHost.frame.width - targetCompactFrame.width) > 0.5
                || abs(compactHost.frame.height - targetCompactFrame.height) > 0.5
            compactHost.frame = targetCompactFrame
            if compactFrameChanged {
                compactHost.layoutSubtreeIfNeeded()
            }
            y += saHeight

            adeckDaemonDivider.isInteractive = false
            adeckDaemonDivider.frame = CGRect(x: 8, y: y, width: max(0, w - 16), height: 1)
            y += 1
        }

        if !projectsHeaderView.isHidden {
            let headerH: CGFloat = 24
            projectsHeaderView.frame = CGRect(x: 0, y: y, width: w, height: headerH)
            let iconY = 7 + floor((15 - 12) * 0.5)
            projectsIconView.frame = CGRect(x: 12, y: iconY, width: 12, height: 12)

            var trailingLimit = w - 10
            if !projectsShortcutBadge.isHidden {
                let badgeSize = projectsShortcutBadge.intrinsicContentSize
                let bw = min(badgeSize.width, max(0, w - 80))
                projectsShortcutBadge.frame = CGRect(
                    x: trailingLimit - bw,
                    y: 7 + floor((15 - badgeSize.height) * 0.5),
                    width: bw,
                    height: badgeSize.height
                )
                trailingLimit = projectsShortcutBadge.frame.minX - 6
            }

            let labelX = projectsIconView.frame.maxX + 6
            let countAllowance: CGFloat = projectsCountPill.isHidden ? 0 : 28
            let idealLabelW = AppKitTabRailMetrics.fullTextFieldWidth(projectsLabel)
            let labelW = min(max(0, trailingLimit - labelX - countAllowance), idealLabelW)
            projectsLabel.frame = CGRect(x: labelX, y: 7, width: labelW, height: 15)

            if !projectsCountPill.isHidden {
                let countW = AppKitTabRailMetrics.fullTextFieldWidth(projectsCountLabel)
                let pillW = max(18, countW + 6)
                let pillH: CGFloat = 14
                projectsCountPill.frame = CGRect(
                    x: projectsLabel.frame.maxX + 4,
                    y: 7 + floor((15 - pillH) * 0.5),
                    width: pillW,
                    height: pillH
                )
                projectsCountPill.layer?.cornerRadius = pillH * 0.5
                projectsCountLabel.frame = CGRect(x: 0, y: 1, width: pillW, height: pillH - 2)
            }
            y += headerH
        }

        let scrollBottomY = max(y, h - bottomReserved)
        scrollView.frame = CGRect(x: 0, y: y, width: w, height: max(0, scrollBottomY - y))
        scrollView.contentInsets = NSEdgeInsets(
            top: isExpanded ? AppKitTabRailMetrics.groupTopPadding : TabRailCompactMetrics.verticalPadding,
            left: 0,
            bottom: 8,
            right: 0
        )
        let contentW = max(1, scrollView.contentSize.width)
        if abs(tableColumn.width - contentW) > 0.5 {
            tableColumn.width = contentW
            tableView.setNeedsDisplay(tableView.bounds)
        }
        tableView.sizeLastColumnToFit()

        // Layout bottom bars
        var bottomY = scrollBottomY
        if !reclaimedDivider.isHidden {
            reclaimedDivider.frame = CGRect(x: 0, y: bottomY, width: w, height: 1)
            bottomY += 1
        }
        if !reclaimedBarView.isHidden {
            reclaimedBarView.frame = CGRect(x: 0, y: bottomY, width: w, height: reclaimedH)
            reclaimedIconView.frame = CGRect(x: 10, y: (reclaimedH - 12) * 0.5, width: 12, height: 12)
            let countW = max(16, AppKitTabRailMetrics.fullTextFieldWidth(reclaimedCountLabel))
            reclaimedCountLabel.frame = CGRect(
                x: reclaimedIconView.frame.maxX + 3,
                y: (reclaimedH - 13) * 0.5,
                width: countW,
                height: 13
            )
            let wakeSize = wakeAllButton.intrinsicContentSize
            wakeAllButton.frame = CGRect(
                x: max(reclaimedCountLabel.frame.maxX + 4, w - wakeSize.width - 10),
                y: (reclaimedH - wakeSize.height) * 0.5,
                width: wakeSize.width,
                height: wakeSize.height
            )
            bottomY += reclaimedH
        }

        footerDivider.frame = CGRect(x: 0, y: bottomY, width: w, height: 1)
        bottomY += 1

        footerContainerView.frame = CGRect(x: 0, y: bottomY, width: w, height: max(0, h - bottomY))
        if isExpanded {
            let outerInset: CGFloat = 8
            let spacing: CGFloat = 6
            let availableW = max(0, w - outerInset * 2)
            let showsTabTitle = availableW >= 214
            let tabButtonW: CGFloat = showsTabTitle ? 88 : 36
            let agentButtonW = max(0, availableW - tabButtonW - spacing)
            newAgentFooterButton.showsTitle = agentButtonW >= 72
            newAgentFooterButton.frame = CGRect(x: outerInset, y: 7, width: agentButtonW, height: 36)
            newTabFooterButton.showsTitle = showsTabTitle
            newTabFooterButton.frame = CGRect(
                x: newAgentFooterButton.frame.maxX + spacing,
                y: 7,
                width: tabButtonW,
                height: 36
            )
            compactNewAgentShortcutBadge.isHidden = true
            compactNewTabShortcutBadge.isHidden = true
        } else {
            let tile = TabRailCompactMetrics.tileSize
            let x = floor((w - tile) * 0.5)
            compactNewAgentButton.frame = CGRect(
                x: x,
                y: TabRailCompactMetrics.newTabVerticalPadding,
                width: tile,
                height: tile
            )
            compactNewTabButton.frame = CGRect(
                x: x,
                y: compactNewAgentButton.frame.maxY + 4,
                width: tile,
                height: tile
            )
            let maxCompactBadgeW = max(0, w - 4)
            let agentBadgeSize = compactNewAgentShortcutBadge.intrinsicContentSize
            let agentBadgeW = min(agentBadgeSize.width, maxCompactBadgeW)
            compactNewAgentShortcutBadge.frame = CGRect(
                x: floor((w - agentBadgeW) * 0.5),
                y: floor(compactNewAgentButton.frame.midY - agentBadgeSize.height * 0.5),
                width: agentBadgeW,
                height: agentBadgeSize.height
            )
            let tabBadgeSize = compactNewTabShortcutBadge.intrinsicContentSize
            let tabBadgeW = min(tabBadgeSize.width, maxCompactBadgeW)
            compactNewTabShortcutBadge.frame = CGRect(
                x: floor((w - tabBadgeW) * 0.5),
                y: floor(compactNewTabButton.frame.midY - tabBadgeSize.height * 0.5),
                width: tabBadgeW,
                height: tabBadgeSize.height
            )
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateDividerColors()
        projectsShortcutBadge.refreshAppearance()
        compactNewAgentShortcutBadge.refreshAppearance()
        compactNewTabShortcutBadge.refreshAppearance()
        newAgentFooterButton.refreshAppearance()
        newTabFooterButton.refreshAppearance()
        wakeAllButton.refreshAppearance()
        tableView.setNeedsDisplay(tableView.bounds)

        let visibleRange = tableView.rows(in: tableView.visibleRect)
        guard visibleRange.length > 0 else { return }
        for row in visibleRange.location..<(visibleRange.location + visibleRange.length) {
            let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false)
            if let tabCell = cell as? VerticalTabRowCellView {
                tabCell.refreshAppearance()
            } else if let compactCell = cell as? VerticalCompactTabCellView {
                compactCell.refreshAppearance()
            } else if let groupCell = cell as? VerticalGroupHeaderCellView {
                groupCell.refreshAppearance()
            } else if let hostCell = cell as? VerticalHostDividerCellView {
                hostCell.refreshAppearance()
            }
        }
    }

    private func updateDividerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let subtleSep = NSColor.labelColor.withAlphaComponent(0.065).cgColor
            adeckDaemonDivider.hairlineColor = NSColor.labelColor.withAlphaComponent(0.065)
            adeckDaemonDivider.refreshAppearance()
            reclaimedDivider.layer?.backgroundColor = subtleSep
            footerDivider.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.09).cgColor
            projectsCountPill.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
            CATransaction.commit()
        }
    }

    // MARK: - Model Diffing & O(1) Selection Fast Path

    func applyModelUpdate(
        _ updatedTabs: [WindowTabsModel.Tab],
        presentedByScopeOverride: [String: String]? = nil
    ) {
        let currentAutoGroup = verticalTabRailAutoGroupEnabled()
        let presentingSA = isPresentingAdeckDaemon(presentedByScopeOverride: presentedByScopeOverride)
        let nextFingerprint = updatedTabs.map(NonSelectionTabKey.init)

        // O(1) fast path: when only selection (or AdeckDaemon suppression) changed,
        // update only the affected visible cell views without touching `reloadData()`.
        if nextFingerprint == lastNonSelectionFingerprint,
           currentAutoGroup == lastAutoGroup,
           isExpanded == lastIsExpanded,
           !rows.isEmpty,
           tableView.numberOfRows == rows.count {
            updateSelectionOnly(tabs: updatedTabs, suppressSelection: presentingSA)
            return
        }

        rebuildRows(
            forceReload: true,
            tabsOverride: updatedTabs,
            presentedByScopeOverride: presentedByScopeOverride
        )
    }

    private func updateSelectionOnly(tabs: [WindowTabsModel.Tab], suppressSelection: Bool) {
        let selectedByID = Dictionary(
            uniqueKeysWithValues: tabs.map { ($0.id, !suppressSelection && $0.isSelected) }
        )
        var changedIndices: [Int] = []
        var activeGroupIDs = Set<String>()
        for idx in rows.indices {
            switch rows[idx] {
            case let .tab(tab, groupColor, shortcutHint, isIndented, isSubGroup, wasSelected, insets):
                let nextSelected = selectedByID[tab.id] ?? false
                if nextSelected != wasSelected {
                    let updatedTab = tabs.first(where: { $0.id == tab.id }) ?? tab
                    rows[idx] = .tab(
                        tab: updatedTab,
                        groupColor: groupColor,
                        shortcutHint: shortcutHint,
                        isIndented: isIndented,
                        isSubGroup: isSubGroup,
                        isSelectedVisual: nextSelected,
                        insets: insets
                    )
                    changedIndices.append(idx)
                }
            case let .compactTab(tab, groupColor, shortcutHint, isSubGroup, wasSelected, topGap, bottomGap):
                let nextSelected = selectedByID[tab.id] ?? false
                if nextSelected != wasSelected {
                    let updatedTab = tabs.first(where: { $0.id == tab.id }) ?? tab
                    rows[idx] = .compactTab(
                        tab: updatedTab,
                        groupColor: groupColor,
                        shortcutHint: shortcutHint,
                        isSubGroup: isSubGroup,
                        isSelectedVisual: nextSelected,
                        topGap: topGap,
                        bottomGap: bottomGap
                    )
                    changedIndices.append(idx)
                }
            case let .groupHeader(group, branch, isSubGroup, isCollapsed, wasSelected, topGap, insets):
                let nextSelected = group.allTabs.contains { selectedByID[$0.id] == true }
                if nextSelected {
                    activeGroupIDs.insert(group.id)
                }
                if nextSelected != wasSelected {
                    rows[idx] = .groupHeader(
                        group: group,
                        branch: branch,
                        isSubGroup: isSubGroup,
                        isCollapsed: isCollapsed,
                        containsSelectedVisual: nextSelected,
                        topGap: topGap,
                        insets: insets
                    )
                    changedIndices.append(idx)
                }
            case .hostDivider:
                break
            }
        }

        var didChangeGuideActive = false
        for i in tableView.treeGuideSpans.indices {
            let nextActive = activeGroupIDs.contains(tableView.treeGuideSpans[i].groupID)
            if tableView.treeGuideSpans[i].isActive != nextActive {
                tableView.treeGuideSpans[i].isActive = nextActive
                treeGuideSpanByGroupID[tableView.treeGuideSpans[i].groupID]?.isActive = nextActive
                didChangeGuideActive = true
            }
        }

        lastPresentingAdeckDaemon = suppressSelection
        if shouldShowShortcutBadges() {
            let navigableTabs = navigableTabsForShortcuts(
                currentTabs: tabs,
                autoGroup: verticalTabRailAutoGroupEnabled()
            )
            updateChromeShortcutBadges(
                show: true,
                canNavigateTabs: canNavigateTabs(in: tabs, navigableTabs: navigableTabs)
            )
        }
        guard !changedIndices.isEmpty || didChangeGuideActive else { return }

        selectionOnlyUpdateCount += 1
        for rowIdx in changedIndices {
            let cell = tableView.view(atColumn: 0, row: rowIdx, makeIfNecessary: false)
            switch rows[rowIdx] {
            case .tab(_, _, _, _, _, let isSelected, _):
                (cell as? VerticalTabRowCellView)?.applySelection(isSelected)
            case .compactTab(_, _, _, _, let isSelected, _, _):
                (cell as? VerticalCompactTabCellView)?.applySelection(isSelected)
            case .groupHeader(_, _, _, let isCollapsed, let containsSelected, _, _):
                (cell as? VerticalGroupHeaderCellView)?.applySelection(
                    isCollapsed: isCollapsed,
                    containsSelected: containsSelected
                )
            default:
                break
            }
        }
        if didChangeGuideActive {
            tableView.setNeedsDisplay(tableView.bounds)
        }
    }

    private func refreshTreeGuideLineWidth() {
        let next = CGFloat(SidebarAppearanceSettings.treeGuideWidth())
        guard abs(tableView.treeGuideLineWidth - next) > 0.01 else { return }
        tableView.treeGuideLineWidth = next
        tableView.setNeedsDisplay(tableView.bounds)
    }

    func rebuildRows(
        forceReload: Bool,
        tabsOverride: [WindowTabsModel.Tab]? = nil,
        adeckDaemonEnabledOverride: Bool? = nil,
        presentedByScopeOverride: [String: String]? = nil
    ) {
        if forceReload {
            cancelLiveDragIfNeeded()
        }
        let currentTabs = tabsOverride ?? model.tabs
        let autoGroup = verticalTabRailAutoGroupEnabled()
        let presentingSA = isPresentingAdeckDaemon(
            adeckDaemonEnabledOverride: adeckDaemonEnabledOverride,
            presentedByScopeOverride: presentedByScopeOverride
        )

        lastNonSelectionFingerprint = currentTabs.map(NonSelectionTabKey.init)
        lastAutoGroup = autoGroup
        lastIsExpanded = isExpanded
        lastPresentingAdeckDaemon = presentingSA

        updateProjectsCountBadge(count: currentTabs.count)
        updateHibernatedBadge(for: currentTabs)
        updateSpinnerClockSubscription(for: currentTabs)

        let showShortcuts = shouldShowShortcutBadges()
        let navigableTabs = navigableTabsForShortcuts(
            currentTabs: currentTabs,
            autoGroup: autoGroup
        )
        updateChromeShortcutBadges(
            show: showShortcuts,
            canNavigateTabs: canNavigateTabs(in: currentTabs, navigableTabs: navigableTabs)
        )
        var newRows: [RowItem] = []
        var compactCardSpans: [GroupCardSpan] = []
        var treeGuideSpans: [TreeGuideSpan] = []
        var compactBarSpans: [CompactGroupBarSpan] = []

        currentSections = []
        directTabRowsByGroupID = [:]
        rowRangeByGroupID = [:]
        cardSpanByGroupID = [:]
        treeGuideSpanByGroupID = [:]

        if !isExpanded {
            buildCompactRows(
                currentTabs: currentTabs,
                autoGroup: autoGroup,
                presentingSA: presentingSA,
                showShortcuts: showShortcuts,
                shortcutTabs: navigableTabs,
                rows: &newRows,
                cardSpans: &compactCardSpans,
                barSpans: &compactBarSpans
            )
            updateBranchSubscription(paths: [])
        } else if autoGroup {
            let branchPaths = buildGroupedRows(
                currentTabs: currentTabs,
                presentingSA: presentingSA,
                showShortcuts: showShortcuts,
                shortcutTabs: navigableTabs,
                rows: &newRows,
                treeGuideSpans: &treeGuideSpans
            )
            updateBranchSubscription(paths: branchPaths)
        } else {
            for (idx, tab) in currentTabs.enumerated() {
                let hint = showShortcuts ? model.shortcutHint(for: tab, inOrderedTabs: navigableTabs) : nil
                let bottomPad: CGFloat = (idx < currentTabs.count - 1) ? AppKitTabRailMetrics.rowSpacing : 0
                newRows.append(.tab(
                    tab: tab,
                    groupColor: nil,
                    shortcutHint: hint,
                    isIndented: false,
                    isSubGroup: false,
                    isSelectedVisual: !presentingSA && tab.isSelected,
                    insets: RowInsets(top: 0, bottom: bottomPad, horizontal: AppKitTabRailMetrics.outerHorizontalInset)
                ))
            }
            updateBranchSubscription(paths: [])
        }

        let oldRows = rows
        rows = newRows
        tableView.cardSpans = compactCardSpans
        tableView.treeGuideSpans = treeGuideSpans
        tableView.treeGuideLineWidth = CGFloat(SidebarAppearanceSettings.treeGuideWidth())
        tableView.compactBarSpans = compactBarSpans

        if forceReload {
            applyTableRowsUpdate(from: oldRows, to: newRows)
        }
    }

    private func clearHoveredRowState() {
        if hoveredRow >= 0 {
            hoveredRow = -1
            if let prevID = hoveredTabID {
                TabHoverDetailController.shared.endHover(for: prevID)
                hoveredTabID = nil
            }
        }
    }

    /// Updates `tableView` without calling `NSTableView.reloadData()` whenever
    /// possible. On macOS 26/27 AppKit, `NSTableView.reloadData()` leaks
    /// `NSKeyValueDependency` entries into `tableView._dependencyInfo` for
    /// every recycled row/control on every reload; updating realized cells in
    /// place and applying structural diffs via `beginUpdates()` / `removeRows`
    /// / `insertRows` / `endUpdates()` avoids the leak entirely.
    private func applyTableRowsUpdate(from oldRows: [RowItem], to newRows: [RowItem]) {
        guard !oldRows.isEmpty, tableView.numberOfRows == oldRows.count else {
            fullReloadCount += 1
            clearHoveredRowState()
            tableView.reloadData()
            if !rows.isEmpty {
                tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
            }
            tableView.setNeedsDisplay(tableView.bounds)
            return
        }

        let oldIDs = oldRows.map(\.identity)
        let newIDs = newRows.map(\.identity)

        if oldIDs == newIDs {
            inPlaceRowUpdateCount += 1
            reconfigureRealizedRows()
            var changedHeightRows = IndexSet()
            for idx in newRows.indices where oldRows[idx].rowHeight != newRows[idx].rowHeight {
                changedHeightRows.insert(idx)
            }
            if !changedHeightRows.isEmpty {
                tableView.noteHeightOfRows(withIndexesChanged: changedHeightRows)
            }
            tableView.setNeedsDisplay(tableView.bounds)
            return
        }

        let hasUniqueIdentities = Set(oldIDs).count == oldIDs.count
            && Set(newIDs).count == newIDs.count
        guard hasUniqueIdentities else {
            fullReloadCount += 1
            clearHoveredRowState()
            tableView.reloadData()
            if !rows.isEmpty {
                tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
            }
            tableView.setNeedsDisplay(tableView.bounds)
            return
        }

        structuralDiffUpdateCount += 1
        clearHoveredRowState()

        let diff = newIDs.difference(from: oldIDs)
        var removedOldIndices = IndexSet()
        var insertedNewIndices = IndexSet()
        for change in diff {
            switch change {
            case .remove(let offset, _, _):
                removedOldIndices.insert(offset)
            case .insert(let offset, _, _):
                insertedNewIndices.insert(offset)
            }
        }

        tableView.beginUpdates()
        if !removedOldIndices.isEmpty {
            tableView.removeRows(at: removedOldIndices, withAnimation: [])
        }
        if !insertedNewIndices.isEmpty {
            tableView.insertRows(at: insertedNewIndices, withAnimation: [])
        }
        tableView.endUpdates()

        reconfigureRealizedRows()
        if !rows.isEmpty {
            tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
        }
        tableView.setNeedsDisplay(tableView.bounds)
    }

    private func reconfigureRealizedRows() {
        var mismatchedRows = IndexSet()
        tableView.enumerateAvailableRowViews { [weak self] rowView, row in
            guard let self, self.rows.indices.contains(row) else { return }
            guard rowView.numberOfColumns > 0,
                  let cell = rowView.view(atColumn: 0) as? NSView else {
                return
            }
            if !self.configureExistingCell(cell, for: row) {
                mismatchedRows.insert(row)
            }
        }
        if !mismatchedRows.isEmpty {
            tableView.reloadData(
                forRowIndexes: mismatchedRows,
                columnIndexes: IndexSet(integer: 0)
            )
        }
    }

    @discardableResult
    private func configureExistingCell(_ cell: NSView, for row: Int) -> Bool {
        guard rows.indices.contains(row) else { return false }
        switch rows[row] {
        case let .hostDivider(_, host, topGap):
            guard let hostCell = cell as? VerticalHostDividerCellView else { return false }
            hostCell.configure(host: host, topGap: topGap)
            return true

        case let .groupHeader(group, branch, isSubGroup, isCollapsed, containsSelectedVisual, topGap, insets):
            guard let groupCell = cell as? VerticalGroupHeaderCellView else { return false }
            groupCell.configure(
                group: group,
                branch: branch,
                isSubGroup: isSubGroup,
                isCollapsed: isCollapsed,
                containsSelected: containsSelectedVisual,
                isHovered: row == hoveredRow,
                topGap: topGap,
                insets: insets,
                onNewTab: { [weak self] in
                    self?.handleNewTabInGroup(group)
                }
            )
            return true

        case let .tab(tab, groupColor, shortcutHint, isIndented, isSubGroup, isSelectedVisual, insets):
            guard let tabCell = cell as? VerticalTabRowCellView else { return false }
            tabCell.configure(
                tab: tab,
                groupColor: groupColor,
                shortcutHint: shortcutHint,
                isIndented: isIndented,
                isSubGroup: isSubGroup,
                isSelected: isSelectedVisual,
                isHovered: row == hoveredRow,
                insets: insets,
                spinnerFrameIndex: AgentStatusSpinnerClock.shared.frameIndex,
                onClose: { [weak self] in
                    TabHoverDetailController.shared.dismiss()
                    self?.model.close(tab)
                }
            )
            return true

        case let .compactTab(tab, groupColor, shortcutHint, isSubGroup, isSelectedVisual, topGap, bottomGap):
            guard let compactCell = cell as? VerticalCompactTabCellView else { return false }
            compactCell.configure(
                tab: tab,
                groupColor: groupColor,
                shortcutHint: shortcutHint,
                isSubGroup: isSubGroup,
                isSelected: isSelectedVisual,
                isHovered: row == hoveredRow,
                topGap: topGap,
                bottomGap: bottomGap
            )
            return true
        }
    }

    private func buildGroupedRows(
        currentTabs: [WindowTabsModel.Tab],
        presentingSA: Bool,
        showShortcuts: Bool,
        shortcutTabs: [WindowTabsModel.Tab],
        rows newRows: inout [RowItem],
        treeGuideSpans: inout [TreeGuideSpan]
    ) -> [String] {
        let sections = VerticalTabRail.buildHostSections(from: currentTabs)
        currentSections = sections
        var branchPaths: [String] = []
        let collapseStore = TabGroupCollapseStore.shared
        let outerInset = AppKitTabRailMetrics.outerHorizontalInset
        let level1Leading = outerInset + AppKitTabRailMetrics.treeIndentStep
        let level2Leading = level1Leading + AppKitTabRailMetrics.treeIndentStep

        for section in sections {
            if let host = section.host {
                let topGap: CGFloat = newRows.isEmpty ? 0 : AppKitTabRailMetrics.groupGap
                newRows.append(.hostDivider(id: "host:\(host)", host: host, topGap: topGap))
            }
            for group in section.groups {
                if let gitPath = group.gitPath { branchPaths.append(gitPath) }
                let branch = group.gitPath.flatMap { GitBranchObserver.shared.branchesByPath[$0] }
                let groupNSColor = group.nsColor
                let isGroupCollapsed = collapseStore.isCollapsed(group.id)
                let groupContainsSelected = !presentingSA && group.allTabs.contains(where: \.isSelected)
                let topGap: CGFloat = newRows.isEmpty ? 0 : AppKitTabRailMetrics.groupGap
                let groupFirstRow = newRows.count

                let hasVisibleChildren = !isGroupCollapsed && (!group.tabs.isEmpty || !group.subGroups.isEmpty)
                newRows.append(.groupHeader(
                    group: group,
                    branch: branch,
                    isSubGroup: false,
                    isCollapsed: isGroupCollapsed,
                    containsSelectedVisual: groupContainsSelected,
                    topGap: topGap,
                    insets: RowInsets(
                        top: 0,
                        bottom: hasVisibleChildren ? AppKitTabRailMetrics.groupHeaderGap : 0,
                        leading: outerInset,
                        trailing: outerInset
                    )
                ))

                let firstChildRow = newRows.count
                var directRows: [Int] = []
                var groupTailInset: CGFloat = 0

                if !isGroupCollapsed {
                    for (tabIndex, tab) in group.tabs.enumerated() {
                        let isLastDirect = (tabIndex == group.tabs.count - 1)
                        let bottomPad: CGFloat
                        if !isLastDirect {
                            bottomPad = AppKitTabRailMetrics.rowSpacing
                        } else if !group.subGroups.isEmpty {
                            bottomPad = AppKitTabRailMetrics.subGroupGap
                        } else {
                            bottomPad = 2
                            groupTailInset = 2
                        }
                        let hint = showShortcuts ? model.shortcutHint(for: tab, inOrderedTabs: shortcutTabs) : nil
                        directRows.append(newRows.count)
                        newRows.append(.tab(
                            tab: tab,
                            groupColor: groupNSColor,
                            shortcutHint: hint,
                            isIndented: true,
                            isSubGroup: false,
                            isSelectedVisual: !presentingSA && tab.isSelected,
                            insets: RowInsets(
                                top: 0,
                                bottom: bottomPad,
                                leading: level1Leading,
                                trailing: outerInset
                            )
                        ))
                    }
                    directTabRowsByGroupID[group.id] = directRows

                    for (subIndex, sub) in group.subGroups.enumerated() {
                        if let subGitPath = sub.gitPath { branchPaths.append(subGitPath) }
                        let subBranch = sub.gitPath.flatMap { GitBranchObserver.shared.branchesByPath[$0] }
                        let subNSColor = sub.nsColor
                        let isSubCollapsed = collapseStore.isCollapsed(sub.id)
                        let subContainsSelected = !presentingSA && sub.allTabs.contains(where: \.isSelected)
                        let isLastSubGroup = (subIndex == group.subGroups.count - 1)
                        let subFirstRow = newRows.count
                        let hasVisibleSubTabs = !isSubCollapsed && !sub.tabs.isEmpty

                        let subOuterTailPad: CGFloat = isLastSubGroup ? 2 : AppKitTabRailMetrics.subGroupGap
                        if isLastSubGroup {
                            groupTailInset = subOuterTailPad
                        }

                        newRows.append(.groupHeader(
                            group: sub,
                            branch: subBranch,
                            isSubGroup: true,
                            isCollapsed: isSubCollapsed,
                            containsSelectedVisual: subContainsSelected,
                            topGap: 0,
                            insets: RowInsets(
                                top: 0,
                                bottom: hasVisibleSubTabs ? AppKitTabRailMetrics.groupHeaderGap : subOuterTailPad,
                                leading: level1Leading,
                                trailing: outerInset
                            )
                        ))

                        let subChildFirstRow = newRows.count
                        var subRows: [Int] = []
                        if !isSubCollapsed {
                            for (subTabIdx, tab) in sub.tabs.enumerated() {
                                let isLastInSub = (subTabIdx == sub.tabs.count - 1)
                                let bottomPad = isLastInSub ? subOuterTailPad : AppKitTabRailMetrics.rowSpacing
                                let hint = showShortcuts ? model.shortcutHint(for: tab, inOrderedTabs: shortcutTabs) : nil
                                subRows.append(newRows.count)
                                newRows.append(.tab(
                                    tab: tab,
                                    groupColor: subNSColor,
                                    shortcutHint: hint,
                                    isIndented: true,
                                    isSubGroup: true,
                                    isSelectedVisual: !presentingSA && tab.isSelected,
                                    insets: RowInsets(
                                        top: 0,
                                        bottom: bottomPad,
                                        leading: level2Leading,
                                        trailing: outerInset
                                    )
                                ))
                            }
                        }
                        directTabRowsByGroupID[sub.id] = subRows

                        let subLastRow = newRows.count - 1
                        rowRangeByGroupID[sub.id] = subFirstRow...subLastRow
                        let subSpan = GroupCardSpan(
                            groupID: sub.id,
                            firstRow: subFirstRow,
                            lastRow: subLastRow,
                            topOffset: 0,
                            bottomInset: subOuterTailPad,
                            leadingInset: level1Leading,
                            trailingInset: outerInset,
                            cornerRadius: AppKitTabRailMetrics.subGroupCornerRadius,
                            color: subNSColor
                        )
                        cardSpanByGroupID[sub.id] = subSpan

                        if subChildFirstRow <= subLastRow {
                            let subGuide = TreeGuideSpan(
                                groupID: sub.id,
                                firstChildRow: subChildFirstRow,
                                lastChildRow: subLastRow,
                                bottomTailInset: subOuterTailPad,
                                centerX: AppKitTabRailMetrics.subGroupGuideCenterX,
                                color: subNSColor,
                                isActive: subContainsSelected
                            )
                            treeGuideSpanByGroupID[sub.id] = subGuide
                            treeGuideSpans.append(subGuide)
                        }
                    }
                } else {
                    directTabRowsByGroupID[group.id] = []
                }

                let groupLastRow = newRows.count - 1
                rowRangeByGroupID[group.id] = groupFirstRow...groupLastRow
                let groupSpan = GroupCardSpan(
                    groupID: group.id,
                    firstRow: groupFirstRow,
                    lastRow: groupLastRow,
                    topOffset: topGap,
                    bottomInset: groupTailInset,
                    horizontalInset: outerInset,
                    cornerRadius: AppKitTabRailMetrics.groupCornerRadius,
                    color: groupNSColor
                )
                cardSpanByGroupID[group.id] = groupSpan

                if firstChildRow <= groupLastRow {
                    let guide = TreeGuideSpan(
                        groupID: group.id,
                        firstChildRow: firstChildRow,
                        lastChildRow: groupLastRow,
                        bottomTailInset: groupTailInset,
                        centerX: AppKitTabRailMetrics.topLevelGuideCenterX,
                        color: groupNSColor,
                        isActive: groupContainsSelected
                    )
                    treeGuideSpanByGroupID[group.id] = guide
                    treeGuideSpans.append(guide)
                }
            }
        }

        return branchPaths
    }

    private func buildCompactRows(
        currentTabs: [WindowTabsModel.Tab],
        autoGroup: Bool,
        presentingSA: Bool,
        showShortcuts: Bool,
        shortcutTabs: [WindowTabsModel.Tab],
        rows newRows: inout [RowItem],
        cardSpans: inout [GroupCardSpan],
        barSpans: inout [CompactGroupBarSpan]
    ) {
        if autoGroup {
            let sections = VerticalTabRail.buildHostSections(from: currentTabs)
            for section in sections {
                for group in section.groups {
                    let groupColor = group.nsColor
                    let groupTopGap: CGFloat = newRows.isEmpty ? 0 : 8
                    let groupFirstRow = newRows.count

                    for (idx, tab) in group.tabs.enumerated() {
                        let isFirst = (idx == 0)
                        let isLastDirect = (idx == group.tabs.count - 1)
                        let topGap: CGFloat = isFirst ? groupTopGap : 0
                        let bottomGap: CGFloat = (!isLastDirect || !group.subGroups.isEmpty) ? 4 : 0
                        let hint = showShortcuts ? model.shortcutHint(for: tab, inOrderedTabs: shortcutTabs) : nil
                        newRows.append(.compactTab(
                            tab: tab,
                            groupColor: groupColor,
                            shortcutHint: hint,
                            isSubGroup: false,
                            isSelectedVisual: !presentingSA && tab.isSelected,
                            topGap: topGap,
                            bottomGap: bottomGap
                        ))
                    }

                    for (subIdx, sub) in group.subGroups.enumerated() {
                        let subColor = sub.nsColor
                        let isLastSub = (subIdx == group.subGroups.count - 1)
                        let subFirstRow = newRows.count
                        let subStartsGroup = (group.tabs.isEmpty && subIdx == 0)

                        for (tIdx, tab) in sub.tabs.enumerated() {
                            let isFirst = (tIdx == 0)
                            let isLast = (tIdx == sub.tabs.count - 1)
                            let topGap: CGFloat = isFirst ? ((subStartsGroup ? groupTopGap : 0) + 2) : 0
                            let bottomGap: CGFloat = isLast ? (2 + (isLastSub ? 0 : 4)) : 3
                            let hint = showShortcuts ? model.shortcutHint(for: tab, inOrderedTabs: shortcutTabs) : nil
                            newRows.append(.compactTab(
                                tab: tab,
                                groupColor: subColor,
                                shortcutHint: hint,
                                isSubGroup: true,
                                isSelectedVisual: !presentingSA && tab.isSelected,
                                topGap: topGap,
                                bottomGap: bottomGap
                            ))
                        }

                        if subFirstRow < newRows.count {
                            let subLastRow = newRows.count - 1
                            cardSpans.append(GroupCardSpan(
                                groupID: sub.id,
                                firstRow: subFirstRow,
                                lastRow: subLastRow,
                                topOffset: subStartsGroup ? groupTopGap : 0,
                                bottomInset: isLastSub ? 0 : 4,
                                leadingInset: 13,
                                trailingInset: 7,
                                cornerRadius: 9,
                                color: subColor
                            ))
                        }
                    }

                    if groupFirstRow < newRows.count {
                        barSpans.append(CompactGroupBarSpan(
                            firstRow: groupFirstRow,
                            lastRow: newRows.count - 1,
                            topOffset: groupTopGap,
                            bottomInset: 0,
                            color: groupColor
                        ))
                    }
                }
            }
        } else {
            let groupFirstRow = newRows.count
            for (idx, tab) in currentTabs.enumerated() {
                let hint = showShortcuts ? model.shortcutHint(for: tab, inOrderedTabs: shortcutTabs) : nil
                newRows.append(.compactTab(
                    tab: tab,
                    groupColor: AppKitTabRailMetrics.accent,
                    shortcutHint: hint,
                    isSubGroup: false,
                    isSelectedVisual: !presentingSA && tab.isSelected,
                    topGap: 0,
                    bottomGap: idx < currentTabs.count - 1 ? 4 : 0
                ))
            }
            if groupFirstRow < newRows.count {
                barSpans.append(CompactGroupBarSpan(
                    firstRow: groupFirstRow,
                    lastRow: newRows.count - 1,
                    topOffset: 0,
                    bottomInset: 0,
                    color: AppKitTabRailMetrics.accent
                ))
            }
        }
    }

    private func updateProjectsCountBadge(count: Int) {
        let shouldShow = count > 0
        projectsCountPill.isHidden = !shouldShow
        if shouldShow {
            projectsCountLabel.stringValue = "\(count)"
        }
        needsLayout = true
    }

    private func updateSpinnerClockSubscription(for tabSnapshot: [WindowTabsModel.Tab]) {
        // Working indicators in the AppKit rail are driven by GPU-composited
        // CoreAnimation 3-dot whisper waves on `TabRailIdentityBadgeView`, avoiding
        // 4Hz main-thread text timer wakeups.
        if isConsumingSpinnerClock {
            isConsumingSpinnerClock = false
            AgentStatusSpinnerClock.shared.removeConsumer(spinnerConsumerID)
        }
    }

    private func updateVisibleWorkingSpinnerFrames(_ frameIndex: Int) {
        let visibleRange = tableView.rows(in: tableView.visibleRect)
        guard visibleRange.length > 0 else { return }
        for row in visibleRange.location..<(visibleRange.location + visibleRange.length) {
            if let tabCell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? VerticalTabRowCellView {
                tabCell.updateWorkingSpinnerFrame(frameIndex)
            }
        }
    }

    private func updateBranchSubscription(paths: [String]) {
        let key = paths.joined(separator: "\u{1}")
        guard key != lastBranchPathsKey else { return }
        lastBranchPathsKey = key
        if paths.isEmpty {
            GitBranchObserver.shared.removeSubscriber(gitBranchSubscriberID)
        } else {
            GitBranchObserver.shared.setPaths(paths, for: gitBranchSubscriberID)
        }
    }

    private func updateVisibleGroupBranches(
        branchesByPath: [String: String]? = nil
    ) {
        let branches = branchesByPath ?? GitBranchObserver.shared.branchesByPath
        let visibleRange = tableView.rows(in: tableView.visibleRect)
        let visibleRows = visibleRange.length > 0
            ? (visibleRange.location..<(visibleRange.location + visibleRange.length))
            : (0..<0)
        for row in rows.indices {
            guard case let .groupHeader(group, _, isSubGroup, isCollapsed, containsSelectedVisual, topGap, insets) = rows[row] else { continue }
            let branch = group.gitPath.flatMap { branches[$0] }
            rows[row] = .groupHeader(
                group: group,
                branch: branch,
                isSubGroup: isSubGroup,
                isCollapsed: isCollapsed,
                containsSelectedVisual: containsSelectedVisual,
                topGap: topGap,
                insets: insets
            )
            if visibleRows.contains(row),
               let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? VerticalGroupHeaderCellView {
                cell.updateBranch(branch)
            }
        }
    }

    private func shouldShowShortcutBadges(
        isCommandHeldOverride: Bool? = nil,
        activeKeyScopeOverride: CommandKeyMonitor.ActiveKeyScope? = nil
    ) -> Bool {
        CommandKeyMonitor.shared.isActive(
            for: model.anchorWindow,
            isCommandHeldOverride: isCommandHeldOverride,
            activeKeyScopeOverride: activeKeyScopeOverride
        )
    }

    private func navigableTabsForShortcuts(
        currentTabs: [WindowTabsModel.Tab],
        autoGroup: Bool
    ) -> [WindowTabsModel.Tab] {
        let collapsedIDs: Set<String> = (autoGroup && isExpanded)
            ? TabGroupCollapseStore.shared.collapsedGroupIDs
            : []
        return WindowTabsModel.visualOrder(
            for: currentTabs,
            autoGroup: autoGroup,
            excludingCollapsedGroupIDs: collapsedIDs
        )
    }

    private func canNavigateTabs(
        in currentTabs: [WindowTabsModel.Tab],
        navigableTabs: [WindowTabsModel.Tab]
    ) -> Bool {
        guard let selectedTab = currentTabs.first(where: \.isSelected) else {
            return navigableTabs.count > 1
        }
        return TerminalTabNavigation.canCycleTabs(
            selected: selectedTab,
            navigableOrder: navigableTabs,
            isSame: { $0.id == $1.id }
        )
    }

    private func updateChromeShortcutBadges(show: Bool, canNavigateTabs: Bool) {
        let bindings = MainWindowCommandShortcutBindings.live(config: ghostty?.config)
        let tabNavHint = (show && canNavigateTabs) ? (bindings.tabNavigationPair ?? "") : ""
        let projectsBadgeChanged = (projectsShortcutBadge.shortcut != tabNavHint)
        projectsShortcutBadge.shortcut = tabNavHint

        let newAgentHint = show ? bindings.newAgent : nil
        let newTabHint = show ? bindings.newTab : nil
        newAgentFooterButton.shortcutHint = newAgentHint
        newTabFooterButton.shortcutHint = newTabHint

        let showCompactBadges = show && !isExpanded
        let compactAgentText = showCompactBadges ? (newAgentHint ?? "") : ""
        let compactTabText = showCompactBadges ? (newTabHint ?? "") : ""
        let compactChanged = (compactNewAgentShortcutBadge.shortcut != compactAgentText)
            || (compactNewTabShortcutBadge.shortcut != compactTabText)
        compactNewAgentShortcutBadge.shortcut = compactAgentText
        compactNewTabShortcutBadge.shortcut = compactTabText
        compactNewAgentButton.alphaValue = compactAgentText.isEmpty ? 1.0 : 0.2
        compactNewTabButton.alphaValue = compactTabText.isEmpty ? 1.0 : 0.2

        if projectsBadgeChanged || compactChanged {
            needsLayout = true
        }
    }

    func updateVisibleShortcutBadges(
        isCommandHeldOverride: Bool? = nil,
        activeKeyScopeOverride: CommandKeyMonitor.ActiveKeyScope? = nil
    ) {
        let show = shouldShowShortcutBadges(
            isCommandHeldOverride: isCommandHeldOverride,
            activeKeyScopeOverride: activeKeyScopeOverride
        )
        let autoGroup = verticalTabRailAutoGroupEnabled()
        let currentTabs = model.tabs
        let navigableTabs = navigableTabsForShortcuts(
            currentTabs: currentTabs,
            autoGroup: autoGroup
        )
        updateChromeShortcutBadges(
            show: show,
            canNavigateTabs: canNavigateTabs(in: currentTabs, navigableTabs: navigableTabs)
        )
        let visibleRange = tableView.rows(in: tableView.visibleRect)
        let visibleRows = visibleRange.length > 0
            ? (visibleRange.location..<(visibleRange.location + visibleRange.length))
            : (0..<0)
        for row in rows.indices {
            switch rows[row] {
            case let .tab(tab, groupColor, _, isIndented, isSubGroup, isSelectedVisual, insets):
                let hint = show ? model.shortcutHint(for: tab, inOrderedTabs: navigableTabs) : nil
                rows[row] = .tab(
                    tab: tab,
                    groupColor: groupColor,
                    shortcutHint: hint,
                    isIndented: isIndented,
                    isSubGroup: isSubGroup,
                    isSelectedVisual: isSelectedVisual,
                    insets: insets
                )
                if visibleRows.contains(row) {
                    (tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? VerticalTabRowCellView)?
                        .updateShortcutHint(hint)
                }
            case let .compactTab(tab, groupColor, _, isSubGroup, isSelectedVisual, topGap, bottomGap):
                let hint = show ? model.shortcutHint(for: tab, inOrderedTabs: navigableTabs) : nil
                rows[row] = .compactTab(
                    tab: tab,
                    groupColor: groupColor,
                    shortcutHint: hint,
                    isSubGroup: isSubGroup,
                    isSelectedVisual: isSelectedVisual,
                    topGap: topGap,
                    bottomGap: bottomGap
                )
                if visibleRows.contains(row) {
                    (tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? VerticalCompactTabCellView)?
                        .updateShortcutHint(hint)
                }
            default:
                break
            }
        }
    }

    private func updateHibernatedBadge(
        for tabSnapshot: [WindowTabsModel.Tab],
        showingHistoryByScopeOverride: [String: Bool]? = nil
    ) {
        let count = tabSnapshot.count { $0.residencyState == .hibernated }
        let shouldShow = isExpanded
            && !isShowingAdeckDaemonHistory(showingHistoryByScopeOverride: showingHistoryByScopeOverride)
            && count > 0
        let visibilityChanged = (reclaimedBarView.isHidden == shouldShow)
        reclaimedDivider.isHidden = !shouldShow
        reclaimedBarView.isHidden = !shouldShow
        if shouldShow {
            reclaimedCountLabel.stringValue = "\(count)"
        }
        if visibilityChanged {
            needsLayout = true
        }
    }

    // MARK: - Hover & Click Actions

    private func updateHoveredRow(_ nextRow: Int) {
        guard nextRow != hoveredRow else { return }
        let previousRow = hoveredRow
        hoveredRow = nextRow

        if previousRow >= 0, previousRow < rows.count {
            (tableView.view(atColumn: 0, row: previousRow, makeIfNecessary: false) as? VerticalTabRowCellView)?
                .setHovered(false)
            (tableView.view(atColumn: 0, row: previousRow, makeIfNecessary: false) as? VerticalCompactTabCellView)?
                .setHovered(false)
            (tableView.view(atColumn: 0, row: previousRow, makeIfNecessary: false) as? VerticalGroupHeaderCellView)?
                .setHovered(false)
        }

        if nextRow >= 0, nextRow < rows.count {
            (tableView.view(atColumn: 0, row: nextRow, makeIfNecessary: false) as? VerticalTabRowCellView)?
                .setHovered(true)
            (tableView.view(atColumn: 0, row: nextRow, makeIfNecessary: false) as? VerticalCompactTabCellView)?
                .setHovered(true)
            (tableView.view(atColumn: 0, row: nextRow, makeIfNecessary: false) as? VerticalGroupHeaderCellView)?
                .setHovered(true)

            let hoveredTab: WindowTabsModel.Tab? = switch rows[nextRow] {
            case .tab(let tab, _, _, _, _, _, _), .compactTab(let tab, _, _, _, _, _, _): tab
            default: nil
            }
            if let hoveredTab, let win = self.window {
                let rowRectInTable = tableView.rect(ofRow: nextRow)
                let rectInWindow = tableView.convert(rowRectInTable, to: nil)
                let rectInScreen = win.convertToScreen(rectInWindow)
                hoveredTabID = ObjectIdentifier(hoveredTab.window)
                TabHoverDetailController.shared.beginHover(
                    for: hoveredTab.window,
                    anchorRectInScreen: rectInScreen,
                    placement: .trailingOfLeftRail
                )
            } else if let prevID = hoveredTabID {
                TabHoverDetailController.shared.endHover(for: prevID)
                hoveredTabID = nil
            }
        } else if let prevID = hoveredTabID {
            TabHoverDetailController.shared.endHover(for: prevID)
            hoveredTabID = nil
        }
    }

    private func handleRowClick(_ row: Int) {
        guard rows.indices.contains(row) else { return }
        switch rows[row] {
        case .tab(let tab, _, _, _, _, _, _), .compactTab(let tab, _, _, _, _, _, _):
            AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: model.anchorWindow)
            model.select(tab)
        case .groupHeader(let group, _, _, _, _, _, _):
            TabGroupCollapseStore.shared.toggleCollapsed(group.id)
        case .hostDivider:
            break
        }
    }

    private func handleNewTabInGroup(_ group: TabGroup) {
        TabGroupCollapseStore.shared.expand(group.id)
        AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: model.anchorWindow)
        model.newTab(in: group)
    }

    func contextMenu(forRow row: Int) -> NSMenu? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row] {
        case .tab(let tab, _, _, _, _, _, _), .compactTab(let tab, _, _, _, _, _, _):
            return makeTabContextMenu(tab: tab, model: model)
        case .groupHeader(let group, _, _, _, _, _, _):
            return makeGroupContextMenu(group: group, model: model)
        case .hostDivider:
            return nil
        }
    }

    @objc private func handleNewTab(_ sender: Any?) {
        AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: model.anchorWindow)
        model.newTab()
    }

    @objc private func handleNewVisualAgent(_ sender: Any?) {
        AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: model.anchorWindow)
        _ = VisualAgentSessionLauncher.openCreationCanvas(
            ghostty: ghostty,
            anchorWindow: model.anchorWindow
        )
    }

    @objc private func handleWakeHibernated(_ sender: Any?) {
        model.wakeHibernatedTabsInGroup()
    }

    // MARK: - 120Hz Zero-Snapshot Live Drag-to-Reorder (Tabs, Groups & Nested Sub-Projects)

    private struct CardDragSlot {
        let groupID: String
        let descendantGroupIDs: [String]
        let rowRange: ClosedRange<Int>
        let cardRect: CGRect
        let tabIDs: [WindowTabsModel.Tab.ID]
        var backdropViews: [NSView] = []
    }

    private enum LiveDragKind {
        case tab(
            tabID: WindowTabsModel.Tab.ID,
            ownerGroupID: String?, // nil in flat (ungrouped) mode
            siblingRows: [Int],
            startSlot: Int,
            currentSlot: Int,
            startRowMinY: CGFloat,
            draggedRowView: NSView
        )
        case card(
            sectionIndex: Int,
            parentGroupIndex: Int?, // nil for top-level group drag; non-nil for nested sub-project drag
            gap: CGFloat,
            sectionStartY: CGFloat,
            slots: [CardDragSlot],
            workingOrder: [Int],
            startSlot: Int
        )
    }

    private struct LiveDragSession {
        var kind: LiveDragKind
    }

    private func canStartLiveDrag(atRow row: Int) -> Bool {
        guard isExpanded, rows.indices.contains(row) else { return false }
        switch rows[row] {
        case .tab:
            if !lastAutoGroup {
                return rows.count > 1
            }
            if let owner = owningGroupID(forTabRow: row),
               let siblings = directTabRowsByGroupID[owner] {
                if siblings.count > 1 { return true }
                // When a group/sub-group only holds a single direct tab, dragging
                // that row falls back to dragging its enclosing card cleanly.
                return canDragEnclosingCard(forGroupID: owner)
            }
            return false
        case .groupHeader(let group, _, let isSubGroup, _, _, _, _):
            if isSubGroup {
                return canDragSubGroup(group.id)
            } else {
                return canDragTopLevelGroup(group.id)
            }
        case .hostDivider, .compactTab:
            return false
        }
    }

    private func canDragTopLevelGroup(_ groupID: String) -> Bool {
        for section in currentSections where section.groups.contains(where: { $0.id == groupID }) {
            return section.groups.count > 1
        }
        return false
    }

    private func canDragSubGroup(_ subGroupID: String) -> Bool {
        for section in currentSections {
            for parent in section.groups where parent.subGroups.contains(where: { $0.id == subGroupID }) {
                return parent.subGroups.count > 1
            }
        }
        return false
    }

    private func canDragEnclosingCard(forGroupID groupID: String) -> Bool {
        for section in currentSections {
            for group in section.groups {
                if group.id == groupID {
                    return group.subGroups.isEmpty && section.groups.count > 1
                }
                if group.subGroups.contains(where: { $0.id == groupID }) {
                    return group.subGroups.count > 1
                }
            }
        }
        return false
    }

    private func owningGroupID(forTabRow row: Int) -> String? {
        for (groupID, tabRows) in directTabRowsByGroupID where tabRows.contains(row) {
            return groupID
        }
        return nil
    }

    @discardableResult
    func beginLiveDrag(atRow row: Int, startPoint: NSPoint) -> Bool {
        cancelLiveDragIfNeeded()
        guard isExpanded, rows.indices.contains(row) else { return false }
        TabHoverDetailController.shared.dismiss()
        updateHoveredRow(-1)

        switch rows[row] {
        case let .tab(tab, _, _, _, _, _, _):
            let ownerGroupID = lastAutoGroup ? owningGroupID(forTabRow: row) : nil
            let siblingRows: [Int]
            if let ownerGroupID {
                siblingRows = directTabRowsByGroupID[ownerGroupID] ?? []
            } else {
                siblingRows = Array(0..<rows.count)
            }
            if siblingRows.count <= 1, let ownerGroupID {
                if canDragSubGroup(ownerGroupID) {
                    return beginSubGroupCardDrag(subGroupID: ownerGroupID)
                }
                if canDragTopLevelGroup(ownerGroupID) {
                    return beginGroupCardDrag(groupID: ownerGroupID)
                }
                return false
            }
            guard siblingRows.count > 1,
                  let startSlot = siblingRows.firstIndex(of: row),
                  let draggedRowView = tableView.rowView(atRow: row, makeIfNecessary: true) else {
                return false
            }

            // Elevate the real live NSTableRowView directly (zero bitmap snapshots,
            // zero Retina scaling issues, full CAShapeLayer dashed border fidelity).
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for siblingRow in siblingRows {
                if let rv = tableView.rowView(atRow: siblingRow, makeIfNecessary: false) {
                    rv.wantsLayer = true
                    rv.layer?.zPosition = (siblingRow == row) ? 100 : 20
                }
            }
            draggedRowView.alphaValue = 0.92
            draggedRowView.layer?.masksToBounds = false
            draggedRowView.layer?.shadowColor = NSColor.black.cgColor
            draggedRowView.layer?.shadowOpacity = 0.28
            draggedRowView.layer?.shadowRadius = 8
            draggedRowView.layer?.shadowOffset = CGSize(width: 0, height: -2)
            CATransaction.commit()

            let startRowMinY = tableView.rect(ofRow: row).minY
            liveDragSession = LiveDragSession(
                kind: .tab(
                    tabID: tab.id,
                    ownerGroupID: ownerGroupID,
                    siblingRows: siblingRows,
                    startSlot: startSlot,
                    currentSlot: startSlot,
                    startRowMinY: startRowMinY,
                    draggedRowView: draggedRowView
                )
            )
            return true

        case let .groupHeader(group, _, isSubGroup, _, _, _, _):
            if isSubGroup {
                return beginSubGroupCardDrag(subGroupID: group.id)
            } else {
                return beginGroupCardDrag(groupID: group.id)
            }

        case .hostDivider, .compactTab:
            return false
        }
    }

    private func beginGroupCardDrag(groupID: String) -> Bool {
        for (si, section) in currentSections.enumerated() {
            guard let startSlot = section.groups.firstIndex(where: { $0.id == groupID }),
                  section.groups.count > 1 else { continue }

            var slots: [CardDragSlot] = []
            for group in section.groups {
                guard let rowRange = rowRangeByGroupID[group.id],
                      let span = cardSpanByGroupID[group.id] else { return false }
                let cardRect = rectForCardSpan(span)
                let descendants = [group.id] + group.subGroups.map(\.id)
                slots.append(CardDragSlot(
                    groupID: group.id,
                    descendantGroupIDs: descendants,
                    rowRange: rowRange,
                    cardRect: cardRect,
                    tabIDs: group.allTabs.map(\.id),
                    backdropViews: []
                ))
            }
            return mountCardDragSession(
                sectionIndex: si,
                parentGroupIndex: nil,
                gap: AppKitTabRailMetrics.groupGap,
                slots: slots,
                startSlot: startSlot
            )
        }
        return false
    }

    private func beginSubGroupCardDrag(subGroupID: String) -> Bool {
        for (si, section) in currentSections.enumerated() {
            for (gi, parent) in section.groups.enumerated() {
                guard let startSlot = parent.subGroups.firstIndex(where: { $0.id == subGroupID }),
                      parent.subGroups.count > 1 else { continue }

                var slots: [CardDragSlot] = []
                for sub in parent.subGroups {
                    guard let rowRange = rowRangeByGroupID[sub.id],
                          let span = cardSpanByGroupID[sub.id] else { return false }
                    let cardRect = rectForCardSpan(span)
                    slots.append(CardDragSlot(
                        groupID: sub.id,
                        descendantGroupIDs: [sub.id],
                        rowRange: rowRange,
                        cardRect: cardRect,
                        tabIDs: sub.allTabs.map(\.id),
                        backdropViews: []
                    ))
                }
                return mountCardDragSession(
                    sectionIndex: si,
                    parentGroupIndex: gi,
                    gap: AppKitTabRailMetrics.subGroupGap,
                    slots: slots,
                    startSlot: startSlot
                )
            }
        }
        return false
    }

    private func mountCardDragSession(
        sectionIndex: Int,
        parentGroupIndex: Int?,
        gap: CGFloat,
        slots initialSlots: [CardDragSlot],
        startSlot: Int
    ) -> Bool {
        guard let firstSlot = initialSlots.first else { return false }
        var slots = initialSlots
        var hiddenIDs = Set<String>()

        // Mount pure-vector card backdrops behind the real live NSTableRowViews and
        // sort via CoreAnimation `zPosition` (zero bitmap snapshots, zero DPI/scale issues).
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for idx in slots.indices {
            let isDragged = (idx == startSlot)
            let baseCardZ: CGFloat = isDragged ? 90 : 10
            let subCardZ: CGFloat = isDragged ? 95 : 15
            let rowZ: CGFloat = isDragged ? 100 : 20

            hiddenIDs.formUnion(slots[idx].descendantGroupIDs)

            var backdrops: [NSView] = []
            let currentGuideWidth = tableView.treeGuideLineWidth
            for (descIdx, descID) in slots[idx].descendantGroupIDs.enumerated() {
                guard let span = cardSpanByGroupID[descID] else { continue }
                let spanRect = rectForCardSpan(span)
                var guideRelativeRect: CGRect?
                var guideColor: NSColor?
                var guideIsActive = false
                if currentGuideWidth > 0, let guide = treeGuideSpanByGroupID[descID],
                   guide.firstChildRow >= 0,
                   guide.lastChildRow >= guide.firstChildRow,
                   guide.lastChildRow < rows.count {
                    let gFirst = tableView.rect(ofRow: guide.firstChildRow)
                    let gLast = tableView.rect(ofRow: guide.lastChildRow)
                    let gTop = gFirst.minY + 3
                    let gBottom = gLast.maxY - guide.bottomTailInset - 3
                    let gH = gBottom - gTop
                    if gH >= 2 {
                        guideRelativeRect = CGRect(
                            x: (guide.centerX - currentGuideWidth * 0.5) - spanRect.minX,
                            y: gTop - spanRect.minY,
                            width: currentGuideWidth,
                            height: gH
                        )
                        guideColor = guide.color
                        guideIsActive = guide.isActive
                    }
                }
                let backdrop = RailVectorCardBackdropView(
                    frame: spanRect,
                    cornerRadius: span.cornerRadius,
                    hasShadow: isDragged && descIdx == 0,
                    guideRelativeRect: guideRelativeRect,
                    guideColor: guideColor,
                    guideIsActive: guideIsActive
                )
                backdrop.layer?.zPosition = (descIdx == 0) ? baseCardZ : subCardZ
                backdrop.alphaValue = isDragged ? 0.94 : 1.0
                tableView.addSubview(backdrop)
                backdrops.append(backdrop)
            }
            slots[idx].backdropViews = backdrops

            for row in slots[idx].rowRange {
                if let rowView = tableView.rowView(atRow: row, makeIfNecessary: false) {
                    rowView.wantsLayer = true
                    rowView.layer?.zPosition = rowZ
                    rowView.alphaValue = isDragged ? 0.94 : 1.0
                }
            }
        }
        tableView.hiddenCardGroupIDs = hiddenIDs
        tableView.setNeedsDisplay(tableView.bounds)
        CATransaction.commit()

        liveDragSession = LiveDragSession(
            kind: .card(
                sectionIndex: sectionIndex,
                parentGroupIndex: parentGroupIndex,
                gap: gap,
                sectionStartY: firstSlot.cardRect.minY,
                slots: slots,
                workingOrder: Array(0..<slots.count),
                startSlot: startSlot
            )
        )
        return true
    }

    private func rectForCardSpan(_ span: GroupCardSpan) -> CGRect {
        let firstRect = tableView.rect(ofRow: span.firstRow)
        let lastRect = tableView.rect(ofRow: span.lastRow)
        let topY = firstRect.minY + span.topOffset
        let bottomY = lastRect.maxY - span.bottomInset
        return CGRect(
            x: span.leadingInset,
            y: topY,
            width: max(1, tableView.bounds.width - span.leadingInset - span.trailingInset),
            height: max(1, bottomY - topY)
        )
    }

    func updateLiveDrag(cursorY: CGFloat, translationY: CGFloat) {
        guard var session = liveDragSession else { return }
        switch session.kind {
        case var .tab(tabID, ownerGroupID, siblingRows, startSlot, currentSlot, startRowMinY, draggedRowView):
            let minY = tableView.rect(ofRow: siblingRows.first!).minY
            let maxY = tableView.rect(ofRow: siblingRows.last!).minY
            let clampedDelta = min(max(startRowMinY + translationY, minY), maxY) - startRowMinY

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            draggedRowView.layer?.transform = CATransform3DMakeTranslation(0, clampedDelta, 0)
            CATransaction.commit()

            let draggedTopY = startRowMinY + clampedDelta
            let draggedBottomY = draggedTopY + AppKitTabRailMetrics.rowHeight
            var targetSlot = currentSlot
            while targetSlot > 0 {
                let prevRowRect = tableView.rect(ofRow: siblingRows[targetSlot - 1])
                let prevCenter = prevRowRect.minY + AppKitTabRailMetrics.rowHeight * 0.5
                if draggedTopY < prevCenter {
                    targetSlot -= 1
                } else {
                    break
                }
            }
            while targetSlot < siblingRows.count - 1 {
                let nextRowRect = tableView.rect(ofRow: siblingRows[targetSlot + 1])
                let nextCenter = nextRowRect.minY + AppKitTabRailMetrics.rowHeight * 0.5
                if draggedBottomY > nextCenter {
                    targetSlot += 1
                } else {
                    break
                }
            }

            if targetSlot != currentSlot {
                currentSlot = targetSlot
                let stepY = AppKitTabRailMetrics.rowHeight + AppKitTabRailMetrics.rowSpacing
                for (slot, rowIdx) in siblingRows.enumerated() where slot != startSlot {
                    let offsetY: CGFloat
                    if startSlot < currentSlot && slot > startSlot && slot <= currentSlot {
                        offsetY = -stepY
                    } else if startSlot > currentSlot && slot >= currentSlot && slot < startSlot {
                        offsetY = stepY
                    } else {
                        offsetY = 0
                    }
                    if let rowView = tableView.rowView(atRow: rowIdx, makeIfNecessary: false) {
                        rowView.wantsLayer = true
                        animateLayerTranslationY(rowView, to: offsetY)
                    }
                }
            }

            session.kind = .tab(
                tabID: tabID,
                ownerGroupID: ownerGroupID,
                siblingRows: siblingRows,
                startSlot: startSlot,
                currentSlot: currentSlot,
                startRowMinY: startRowMinY,
                draggedRowView: draggedRowView
            )
            liveDragSession = session

        case var .card(sectionIndex, parentGroupIndex, gap, sectionStartY, slots, workingOrder, startSlot):
            let startCardRect = slots[startSlot].cardRect
            let totalH = slots.reduce(CGFloat(0)) { $0 + $1.cardRect.height } + CGFloat(max(0, slots.count - 1)) * gap
            let minY = sectionStartY
            let maxY = max(minY, sectionStartY + totalH - startCardRect.height)
            let clampedY = min(max(startCardRect.minY + translationY, minY), maxY)
            let clampedDelta = clampedY - startCardRect.minY

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let dragTransform = CATransform3DMakeTranslation(0, clampedDelta, 0)
            for view in slots[startSlot].backdropViews {
                view.layer?.transform = dragTransform
            }
            for row in slots[startSlot].rowRange {
                tableView.rowView(atRow: row, makeIfNecessary: false)?.layer?.transform = dragTransform
            }
            CATransaction.commit()

            let draggedTopY = clampedY
            let draggedBottomY = clampedY + startCardRect.height
            guard var currentPos = workingOrder.firstIndex(of: startSlot) else { return }
            var didSwap = false

            while currentPos > 0 {
                let prevSlotIdx = workingOrder[currentPos - 1]
                var prevY = sectionStartY
                for i in 0..<(currentPos - 1) {
                    prevY += slots[workingOrder[i]].cardRect.height + gap
                }
                let prevMidY = prevY + slots[prevSlotIdx].cardRect.height * 0.5
                if draggedTopY < prevMidY {
                    workingOrder.swapAt(currentPos, currentPos - 1)
                    currentPos -= 1
                    didSwap = true
                } else {
                    break
                }
            }

            while currentPos < workingOrder.count - 1 {
                let nextSlotIdx = workingOrder[currentPos + 1]
                var nextY = sectionStartY
                for i in 0...currentPos {
                    nextY += slots[workingOrder[i]].cardRect.height + gap
                }
                let nextMidY = nextY + slots[nextSlotIdx].cardRect.height * 0.5
                if draggedBottomY > nextMidY {
                    workingOrder.swapAt(currentPos, currentPos + 1)
                    currentPos += 1
                    didSwap = true
                } else {
                    break
                }
            }

            if didSwap {
                var nextY = sectionStartY
                for slotIdx in workingOrder {
                    let slot = slots[slotIdx]
                    if slotIdx != startSlot {
                        let offsetY = nextY - slot.cardRect.minY
                        for view in slot.backdropViews {
                            animateLayerTranslationY(view, to: offsetY)
                        }
                        for row in slot.rowRange {
                            if let rowView = tableView.rowView(atRow: row, makeIfNecessary: false) {
                                rowView.wantsLayer = true
                                animateLayerTranslationY(rowView, to: offsetY)
                            }
                        }
                    }
                    nextY += slot.cardRect.height + gap
                }
            }

            session.kind = .card(
                sectionIndex: sectionIndex,
                parentGroupIndex: parentGroupIndex,
                gap: gap,
                sectionStartY: sectionStartY,
                slots: slots,
                workingOrder: workingOrder,
                startSlot: startSlot
            )
            liveDragSession = session
        }
    }

    private func animateLayerTranslationY(_ view: NSView, to targetY: CGFloat) {
        guard let layer = view.layer else { return }
        let currentY = (layer.presentation()?.transform.m42) ?? layer.transform.m42
        let anim = CABasicAnimation(keyPath: "transform.translation.y")
        anim.fromValue = currentY
        anim.toValue = targetY
        anim.duration = 0.16
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DMakeTranslation(0, targetY, 0)
        CATransaction.commit()
        layer.add(anim, forKey: "railLiveDragShift")
    }

    func finishLiveDrag(commit: Bool) {
        guard let session = liveDragSession else { return }
        liveDragSession = nil

        switch session.kind {
        case let .tab(tabID, ownerGroupID, siblingRows, startSlot, currentSlot, _, draggedRowView):
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            draggedRowView.alphaValue = 1
            draggedRowView.layer?.shadowOpacity = 0
            draggedRowView.layer?.zPosition = 0
            draggedRowView.layer?.removeAnimation(forKey: "railLiveDragShift")
            draggedRowView.layer?.transform = CATransform3DIdentity
            for rowIdx in siblingRows {
                if let rowView = tableView.rowView(atRow: rowIdx, makeIfNecessary: false) {
                    rowView.alphaValue = 1
                    rowView.layer?.shadowOpacity = 0
                    rowView.layer?.zPosition = 0
                    rowView.layer?.removeAnimation(forKey: "railLiveDragShift")
                    rowView.layer?.transform = CATransform3DIdentity
                }
            }
            if commit && currentSlot != startSlot {
                commitTabReorder(tabID: tabID, ownerGroupID: ownerGroupID, toSlot: currentSlot)
            }
            CATransaction.commit()

        case let .card(sectionIndex, parentGroupIndex, _, _, slots, workingOrder, _):
            let identityOrder = Array(0..<slots.count)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for slot in slots {
                for view in slot.backdropViews {
                    view.removeFromSuperview()
                }
                for row in slot.rowRange {
                    if let rowView = tableView.rowView(atRow: row, makeIfNecessary: false) {
                        rowView.alphaValue = 1
                        rowView.layer?.zPosition = 0
                        rowView.layer?.removeAnimation(forKey: "railLiveDragShift")
                        rowView.layer?.transform = CATransform3DIdentity
                    }
                }
            }
            tableView.hiddenCardGroupIDs = []
            if commit && workingOrder != identityOrder {
                commitCardReorder(
                    sectionIndex: sectionIndex,
                    parentGroupIndex: parentGroupIndex,
                    workingOrder: workingOrder
                )
            } else {
                tableView.setNeedsDisplay(tableView.bounds)
            }
            CATransaction.commit()
        }
    }

    private func cancelLiveDragIfNeeded() {
        guard liveDragSession != nil else { return }
        finishLiveDrag(commit: false)
    }

    /// Reorders a single tab within its owning group (or flat list) and applies
    /// the resulting order to `WindowTabsModel`. Exposed as internal for unit tests.
    func commitTabReorder(tabID: WindowTabsModel.Tab.ID, ownerGroupID: String?, toSlot targetSlot: Int) {
        guard let ownerGroupID else {
            model.moveTab(id: tabID, toIndex: targetSlot)
            return
        }
        var updatedSections = currentSections
        for si in updatedSections.indices {
            for gi in updatedSections[si].groups.indices {
                if updatedSections[si].groups[gi].id == ownerGroupID {
                    var tabs = updatedSections[si].groups[gi].tabs
                    guard let from = tabs.firstIndex(where: { $0.id == tabID }) else { return }
                    let clamped = max(0, min(targetSlot, tabs.count - 1))
                    guard clamped != from else { return }
                    let moved = tabs.remove(at: from)
                    tabs.insert(moved, at: clamped)
                    updatedSections[si].groups[gi].tabs = tabs
                    model.applyOrder(updatedSections.flatMap { $0.groups.flatMap { $0.allTabs.map(\.id) } })
                    return
                }
                for sgi in updatedSections[si].groups[gi].subGroups.indices
                    where updatedSections[si].groups[gi].subGroups[sgi].id == ownerGroupID {
                    var tabs = updatedSections[si].groups[gi].subGroups[sgi].tabs
                    guard let from = tabs.firstIndex(where: { $0.id == tabID }) else { return }
                    let clamped = max(0, min(targetSlot, tabs.count - 1))
                    guard clamped != from else { return }
                    let moved = tabs.remove(at: from)
                    tabs.insert(moved, at: clamped)
                    updatedSections[si].groups[gi].subGroups[sgi].tabs = tabs
                    model.applyOrder(updatedSections.flatMap { $0.groups.flatMap { $0.allTabs.map(\.id) } })
                    return
                }
            }
        }
    }

    /// Reorders top-level project groups within a host section or nested sub-project
    /// groups within their parent group, and applies the flattened order to `WindowTabsModel`.
    func commitCardReorder(sectionIndex: Int, parentGroupIndex: Int?, workingOrder: [Int]) {
        guard currentSections.indices.contains(sectionIndex) else { return }
        var updatedSections = currentSections
        if let parentGroupIndex {
            guard updatedSections[sectionIndex].groups.indices.contains(parentGroupIndex) else { return }
            let original = updatedSections[sectionIndex].groups[parentGroupIndex].subGroups
            guard workingOrder.count == original.count else { return }
            updatedSections[sectionIndex].groups[parentGroupIndex].subGroups = workingOrder.map { original[$0] }
        } else {
            let original = updatedSections[sectionIndex].groups
            guard workingOrder.count == original.count else { return }
            updatedSections[sectionIndex].groups = workingOrder.map { original[$0] }
        }
        model.applyOrder(updatedSections.flatMap { $0.groups.flatMap { $0.allTabs.map(\.id) } })
    }

    // MARK: - NSTableViewDataSource

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(
        _ tableView: NSTableView,
        validateDrop info: any NSDraggingInfo,
        proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        let pb = info.draggingPasteboard
        if pb.types?.contains(NSPasteboard.PasteboardType(UTType.ghosttySurfaceId.identifier)) == true {
            return .move
        }
        return []
    }

    func tableView(
        _ tableView: NSTableView,
        acceptDrop info: any NSDraggingInfo,
        row: Int,
        dropOperation: NSTableView.DropOperation
    ) -> Bool {
        let surfaceType = NSPasteboard.PasteboardType(UTType.ghosttySurfaceId.identifier)
        guard let uuidString = info.draggingPasteboard.string(forType: surfaceType),
              let uuid = UUID(uuidString: uuidString) else {
            return false
        }
        let surface = NSApp.windows
            .compactMap { $0.windowController as? BaseTerminalController }
            .compactMap { $0.surfaceTree.root?.leaves().first(where: { $0.id == uuid }) }
            .first
        guard let surface else { return false }
        model.newTab(from: surface)
        return true
    }

    // MARK: - NSTableViewDelegate

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        rows.indices.contains(row) ? rows[row].rowHeight : AppKitTabRailMetrics.rowHeight
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row] {
        case let .hostDivider(_, host, topGap):
            let id = NSUserInterfaceItemIdentifier("RailHostDividerCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? VerticalHostDividerCellView)
                ?? VerticalHostDividerCellView(identifier: id)
            cell.configure(host: host, topGap: topGap)
            return cell

        case let .groupHeader(group, branch, isSubGroup, isCollapsed, containsSelectedVisual, topGap, insets):
            let id = NSUserInterfaceItemIdentifier("RailGroupHeaderCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? VerticalGroupHeaderCellView)
                ?? VerticalGroupHeaderCellView(identifier: id)
            cell.configure(
                group: group,
                branch: branch,
                isSubGroup: isSubGroup,
                isCollapsed: isCollapsed,
                containsSelected: containsSelectedVisual,
                isHovered: row == hoveredRow,
                topGap: topGap,
                insets: insets,
                onNewTab: { [weak self] in
                    self?.handleNewTabInGroup(group)
                }
            )
            return cell

        case let .tab(tab, groupColor, shortcutHint, isIndented, isSubGroup, isSelectedVisual, insets):
            let id = NSUserInterfaceItemIdentifier("RailTabRowCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? VerticalTabRowCellView)
                ?? VerticalTabRowCellView(identifier: id)
            cell.configure(
                tab: tab,
                groupColor: groupColor,
                shortcutHint: shortcutHint,
                isIndented: isIndented,
                isSubGroup: isSubGroup,
                isSelected: isSelectedVisual,
                isHovered: row == hoveredRow,
                insets: insets,
                spinnerFrameIndex: AgentStatusSpinnerClock.shared.frameIndex,
                onClose: { [weak self] in
                    TabHoverDetailController.shared.dismiss()
                    self?.model.close(tab)
                }
            )
            return cell

        case let .compactTab(tab, groupColor, shortcutHint, isSubGroup, isSelectedVisual, topGap, bottomGap):
            let id = NSUserInterfaceItemIdentifier("RailCompactTabCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? VerticalCompactTabCellView)
                ?? VerticalCompactTabCellView(identifier: id)
            cell.configure(
                tab: tab,
                groupColor: groupColor,
                shortcutHint: shortcutHint,
                isSubGroup: isSubGroup,
                isSelected: isSelectedVisual,
                isHovered: row == hoveredRow,
                topGap: topGap,
                bottomGap: bottomGap
            )
            return cell
        }
    }
}

// MARK: - NSTableView Subclass (Continuous Group Cards + Click & NSMenu)

private final class RailTableView: NSTableView {
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var menuProvider: ((Int) -> NSMenu?)?
    var isTabRow: ((Int) -> Bool)?
    var onRowClicked: ((Int) -> Void)?
    var canStartLiveDrag: ((Int) -> Bool)?
    var onBeginLiveDrag: ((Int, NSPoint) -> Bool)?
    var onUpdateLiveDrag: ((CGFloat, CGFloat) -> Void)?
    var onEndLiveDrag: ((Bool) -> Void)?
    var onMouseMovedInTable: ((NSPoint) -> Void)?
    var onMouseExitedTable: (() -> Void)?
    var cardSpans: [VerticalTabRailAppKitView.GroupCardSpan] = []
    var treeGuideSpans: [VerticalTabRailAppKitView.TreeGuideSpan] = []
    var treeGuideLineWidth: CGFloat = CGFloat(SidebarAppearanceSettings.defaultTreeGuideWidth)
    var compactBarSpans: [VerticalTabRailAppKitView.CompactGroupBarSpan] = []
    var hiddenCardGroupIDs: Set<String> = []
    private var hoverTrackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        onMouseMovedInTable?(pt)
    }

    override func mouseExited(with event: NSEvent) {
        onMouseExitedTable?()
    }

    override func drawBackground(inClipRect clipRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rowCount = numberOfRows
        guard rowCount > 0 else { return }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let isDark = TabRailAdaptiveColor.isDarkAppearance(effectiveAppearance)
            let topAlpha = TabRailAdaptiveColor.cardTopFillAlpha(isDark: isDark)
            let bottomAlpha = TabRailAdaptiveColor.cardBottomFillAlpha(isDark: isDark)
            let borderAlpha = TabRailAdaptiveColor.cardBorderAlpha(isDark: isDark)
            let raisedColor = NSColor.labelColor.withAlphaComponent(bottomAlpha)

            for span in cardSpans {
                if !span.groupID.isEmpty, hiddenCardGroupIDs.contains(span.groupID) {
                    continue
                }
                guard span.firstRow >= 0,
                      span.lastRow >= span.firstRow,
                      span.lastRow < rowCount else { continue }
                let firstRect = rect(ofRow: span.firstRow)
                let lastRect = rect(ofRow: span.lastRow)
                let topY = firstRect.minY + span.topOffset
                let bottomY = lastRect.maxY - span.bottomInset
                let cardW = bounds.width - span.leadingInset - span.trailingInset
                let cardH = bottomY - topY
                guard cardW > 4, cardH > 4 else { continue }

                let cardRect = CGRect(x: span.leadingInset, y: topY, width: cardW, height: cardH)
                guard cardRect.intersects(clipRect) else { continue }

                let path = CGPath(
                    roundedRect: cardRect,
                    cornerWidth: span.cornerRadius,
                    cornerHeight: span.cornerRadius,
                    transform: nil
                )
                ctx.saveGState()
                ctx.addPath(path)
                ctx.clip()

                let topColor = span.color.withAlphaComponent(topAlpha).cgColor
                let bottomColor = raisedColor.cgColor
                if let gradient = CGGradient(
                    colorsSpace: colorSpace,
                    colors: [topColor, bottomColor] as CFArray,
                    locations: [0, 1]
                ) {
                    ctx.drawLinearGradient(
                        gradient,
                        start: CGPoint(x: cardRect.minX, y: cardRect.minY),
                        end: CGPoint(x: cardRect.maxX, y: cardRect.maxY),
                        options: []
                    )
                }
                ctx.restoreGState()

                let strokeRect = cardRect.insetBy(dx: 0.5, dy: 0.5)
                let strokeRadius = max(0, span.cornerRadius - 0.5)
                let strokePath = CGPath(
                    roundedRect: strokeRect,
                    cornerWidth: strokeRadius,
                    cornerHeight: strokeRadius,
                    transform: nil
                )
                ctx.saveGState()
                ctx.addPath(strokePath)
                ctx.setStrokeColor(span.color.withAlphaComponent(borderAlpha).cgColor)
                ctx.setLineWidth(1)
                ctx.strokePath()
                ctx.restoreGState()
            }

            if treeGuideLineWidth > 0 {
                let halfW = treeGuideLineWidth * 0.5
                for guide in treeGuideSpans {
                    if !guide.groupID.isEmpty, hiddenCardGroupIDs.contains(guide.groupID) {
                        continue
                    }
                    guard guide.firstChildRow >= 0,
                          guide.lastChildRow >= guide.firstChildRow,
                          guide.lastChildRow < rowCount else { continue }
                    let firstRect = rect(ofRow: guide.firstChildRow)
                    let lastRect = rect(ofRow: guide.lastChildRow)
                    let topY = firstRect.minY + 3
                    let bottomY = lastRect.maxY - guide.bottomTailInset - 3
                    let lineH = bottomY - topY
                    guard lineH >= 2 else { continue }

                    let lineRect = CGRect(
                        x: guide.centerX - halfW,
                        y: topY,
                        width: treeGuideLineWidth,
                        height: lineH
                    )
                    guard lineRect.intersects(clipRect) else { continue }

                    let alpha = TabRailAdaptiveColor.treeGuideAlpha(
                        isDark: isDark,
                        isActive: guide.isActive
                    )
                    let radius = min(halfW, lineH * 0.5)
                    let linePath = CGPath(
                        roundedRect: lineRect,
                        cornerWidth: radius,
                        cornerHeight: radius,
                        transform: nil
                    )
                    ctx.saveGState()
                    ctx.addPath(linePath)
                    ctx.setFillColor(guide.color.withAlphaComponent(alpha).cgColor)
                    ctx.fillPath()
                    ctx.restoreGState()
                }
            }

            for bar in compactBarSpans {
                guard bar.firstRow >= 0,
                      bar.lastRow >= bar.firstRow,
                      bar.lastRow < rowCount else { continue }
                let firstRect = rect(ofRow: bar.firstRow)
                let lastRect = rect(ofRow: bar.lastRow)
                let topY = firstRect.minY + bar.topOffset
                let bottomY = lastRect.maxY - bar.bottomInset
                let barH = bottomY - topY
                guard barH > 2 else { continue }

                let barRect = CGRect(x: 6, y: topY, width: 3, height: barH)
                guard barRect.intersects(clipRect) else { continue }

                let barPath = CGPath(
                    roundedRect: barRect,
                    cornerWidth: 1.5,
                    cornerHeight: 1.5,
                    transform: nil
                )
                ctx.saveGState()
                ctx.addPath(barPath)
                ctx.setFillColor(bar.color.cgColor)
                ctx.fillPath()
                ctx.restoreGState()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let downPoint = convert(event.locationInWindow, from: nil)
        let downRow = self.row(at: downPoint)
        guard downRow >= 0 else { return }

        let clickedTabOnDown = isTabRow?(downRow) == true
        if clickedTabOnDown {
            // Switch tabs immediately on mouseDown (matching Codex / Chrome /
            // Safari / Finder) instead of waiting ~100ms for mouseUp, and flush
            // the CATransaction before entering the modal eventTracking loop so
            // reparented chrome and window ordering commit atomically.
            onRowClicked?(downRow)
            CATransaction.flush()
        }

        guard canStartLiveDrag?(downRow) == true, self.window != nil else {
            if !clickedTabOnDown {
                onRowClicked?(downRow)
            }
            return
        }

        let downScreenPoint = event.window?.convertPoint(toScreen: event.locationInWindow)
            ?? NSEvent.mouseLocation
        var isDragging = false
        var finished = false
        let dragThreshold: CGFloat = 6

        // Poll `NSApp.nextEvent` (not the pre-click `window.nextEvent`) so live
        // drag-to-reorder continues smoothly even when `onRowClicked` reparented
        // the shared rail view into the newly selected tab's `NSWindow`.
        while !finished, let nextEvent = NSApp.nextEvent(
            matching: [.leftMouseDragged, .leftMouseUp, .keyDown],
            until: .distantFuture,
            inMode: .eventTracking,
            dequeue: true
        ) {
            let screenPt = nextEvent.window?.convertPoint(toScreen: nextEvent.locationInWindow)
                ?? NSEvent.mouseLocation
            let localPt: NSPoint = {
                if let currentWindow = self.window {
                    let windowPt = currentWindow.convertPoint(fromScreen: screenPt)
                    return convert(windowPt, from: nil)
                }
                return downPoint
            }()

            switch nextEvent.type {
            case .leftMouseDragged:
                let dist = hypot(screenPt.x - downScreenPoint.x, screenPt.y - downScreenPoint.y)
                if !isDragging {
                    guard dist >= dragThreshold else { continue }
                    if onBeginLiveDrag?(downRow, downPoint) == true {
                        isDragging = true
                        NSCursor.closedHand.push()
                    } else {
                        continue
                    }
                }
                if isDragging {
                    autoscroll(with: nextEvent)
                    let updatedScreenPt = nextEvent.window?.convertPoint(toScreen: nextEvent.locationInWindow)
                        ?? NSEvent.mouseLocation
                    let updatedPt: NSPoint = {
                        if let currentWindow = self.window {
                            return convert(currentWindow.convertPoint(fromScreen: updatedScreenPt), from: nil)
                        }
                        return localPt
                    }()
                    onUpdateLiveDrag?(updatedPt.y, updatedPt.y - downPoint.y)
                }

            case .keyDown:
                if nextEvent.keyCode == 53, isDragging { // Escape cancels drag
                    NSCursor.pop()
                    onEndLiveDrag?(false)
                    isDragging = false
                    finished = true
                }

            case .leftMouseUp:
                if isDragging {
                    NSCursor.pop()
                    onEndLiveDrag?(true)
                } else if !clickedTabOnDown, self.row(at: localPt) == downRow {
                    onRowClicked?(downRow)
                }
                onMouseMovedInTable?(localPt)
                finished = true

            default:
                break
            }
        }

        if isDragging && !finished {
            NSCursor.pop()
            onEndLiveDrag?(false)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let pt = convert(event.locationInWindow, from: nil)
        let row = self.row(at: pt)
        guard row >= 0 else { return nil }
        return menuProvider?(row)
    }
}

// MARK: - Vector Card Backdrop for Zero-Snapshot 120Hz Group Drag

/// Pure-vector backdrop mounted behind live `NSTableRowView`s during group /
/// sub-group drags so clusters animate at 120Hz with zero bitmap snapshots.
/// Resting sibling clusters draw only their colored vertical tree guide line,
/// while the actively dragged cluster lifts onto a crisp neutral shadowed plate.
@MainActor
private final class RailVectorCardBackdropView: NSView {
    private let cornerRadius: CGFloat
    private let isFloatingDragged: Bool
    private let guideRelativeRect: CGRect?
    private let guideColor: NSColor?
    private let guideIsActive: Bool

    init(
        frame: CGRect,
        cornerRadius: CGFloat,
        hasShadow: Bool,
        guideRelativeRect: CGRect? = nil,
        guideColor: NSColor? = nil,
        guideIsActive: Bool = false
    ) {
        self.cornerRadius = cornerRadius
        self.isFloatingDragged = hasShadow
        self.guideRelativeRect = guideRelativeRect
        self.guideColor = guideColor
        self.guideIsActive = guideIsActive
        super.init(frame: frame)
        wantsLayer = true
        if hasShadow {
            layer?.masksToBounds = false
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = 0.24
            layer?.shadowRadius = 10
            layer?.shadowOffset = CGSize(width: 0, height: -3)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = TabRailAdaptiveColor.isDarkAppearance(effectiveAppearance)

            if isFloatingDragged {
                let rect = bounds
                let path = CGPath(
                    roundedRect: rect,
                    cornerWidth: cornerRadius,
                    cornerHeight: cornerRadius,
                    transform: nil
                )
                ctx.saveGState()
                ctx.addPath(path)
                ctx.setFillColor(NSColor.underPageBackgroundColor.withAlphaComponent(isDark ? 0.94 : 0.96).cgColor)
                ctx.fillPath()
                ctx.restoreGState()

                let strokeRect = rect.insetBy(dx: 0.5, dy: 0.5)
                let strokeRadius = max(0, cornerRadius - 0.5)
                let strokePath = CGPath(
                    roundedRect: strokeRect,
                    cornerWidth: strokeRadius,
                    cornerHeight: strokeRadius,
                    transform: nil
                )
                ctx.saveGState()
                ctx.addPath(strokePath)
                ctx.setStrokeColor(NSColor.labelColor.withAlphaComponent(isDark ? 0.12 : 0.10).cgColor)
                ctx.setLineWidth(1)
                ctx.strokePath()
                ctx.restoreGState()
            }

            if let gRect = guideRelativeRect, let gColor = guideColor, gRect.width > 0, gRect.height >= 2 {
                let alpha = TabRailAdaptiveColor.treeGuideAlpha(isDark: isDark, isActive: guideIsActive)
                let radius = min(gRect.width * 0.5, gRect.height * 0.5)
                let guidePath = CGPath(
                    roundedRect: gRect,
                    cornerWidth: radius,
                    cornerHeight: radius,
                    transform: nil
                )
                ctx.saveGState()
                ctx.addPath(guidePath)
                ctx.setFillColor(gColor.withAlphaComponent(alpha).cgColor)
                ctx.fillPath()
                ctx.restoreGState()
            }
        }
    }
}

// MARK: - Helper Chrome Controls

private final class ProjectsHeaderNSView: NSView {
    var menuProvider: (() -> NSMenu?)?

    override var isFlipped: Bool { true }

    override func menu(for event: NSEvent) -> NSMenu? {
        menuProvider?()
    }
}

@MainActor
private final class RailCapsuleButton: NSView {
    var onClick: (() -> Void)?

    private let label = NSTextField(labelWithString: "")
    private var tint: NSColor = .systemIndigo
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerCurve = .continuous

        label.font = .systemFont(ofSize: 10, weight: .medium)
        label.alignment = .center
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func configure(title: String, tint: NSColor) {
        self.tint = tint
        label.stringValue = title
        label.textColor = tint
        refreshAppearance()
        needsLayout = true
    }

    override var intrinsicContentSize: NSSize {
        let w = AppKitTabRailMetrics.fullTextFieldWidth(label)
        let h = ceil(label.intrinsicContentSize.height)
        return NSSize(width: w + 8, height: h + 4)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = tint.withAlphaComponent(isHovered ? 0.20 : 0.12).cgColor
        }
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height * 0.5
        let sz = label.intrinsicContentSize
        label.frame = CGRect(
            x: 4,
            y: floor((bounds.height - sz.height) * 0.5),
            width: max(0, bounds.width - 8),
            height: ceil(sz.height)
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onClick?()
        }
    }
}

@MainActor
private final class RailNewTabFooterButton: NSView {
    var onClick: (() -> Void)?
    var showsTitle: Bool = true {
        didSet {
            guard showsTitle != oldValue else { return }
            titleLabel.isHidden = !showsTitle
            needsLayout = true
        }
    }
    var shortcutHint: String? {
        didSet {
            guard shortcutHint != oldValue else { return }
            shortcutBadge.shortcut = shortcutHint ?? ""
            needsLayout = true
        }
    }

    private let accentTinted: Bool
    private let plusIcon = NSImageView(frame: .zero)
    private let titleLabel: NSTextField
    private let shortcutBadge: AppKitShortcutKeycapView
    private var isHovered = false
    private var isPressed = false
    private var trackingAreaRef: NSTrackingArea?

    init(
        symbolName: String = "plus",
        title: String = String(localized: "New Tab"),
        accentTinted: Bool = false
    ) {
        self.accentTinted = accentTinted
        self.titleLabel = NSTextField(labelWithString: title)
        self.shortcutBadge = AppKitShortcutKeycapView(style: accentTinted ? .accent : .inline)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1

        plusIcon.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        plusIcon.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        plusIcon.contentTintColor = .secondaryLabelColor
        plusIcon.imageScaling = .scaleProportionallyDown
        addSubview(plusIcon)

        titleLabel.font = .systemFont(ofSize: 12, weight: accentTinted ? .medium : .regular)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        addSubview(shortcutBadge)

        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if accentTinted {
                let fillAlpha: CGFloat = isPressed ? 0.22 : (isHovered ? 0.17 : 0.11)
                layer?.backgroundColor = AppKitTabRailMetrics.accent.withAlphaComponent(fillAlpha).cgColor
                layer?.borderColor = AppKitTabRailMetrics.accent.withAlphaComponent(isHovered ? 0.36 : 0.22).cgColor
                plusIcon.contentTintColor = AdeckHighlight.nsForeground
                titleLabel.textColor = isHovered ? .labelColor : .labelColor.withAlphaComponent(0.9)
            } else {
                let fillAlpha: CGFloat = isPressed ? 0.10 : (isHovered ? 0.075 : 0.045)
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(fillAlpha).cgColor
                layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.085).cgColor
                let textColor: NSColor = isHovered ? .labelColor : .secondaryLabelColor
                plusIcon.contentTintColor = textColor
                titleLabel.textColor = textColor
            }
            shortcutBadge.refreshAppearance()
            CATransaction.commit()
        }
    }

    override func layout() {
        super.layout()
        let iconSize: CGFloat = 12
        let hasBadge = !shortcutBadge.isHidden
        let badgeSize = hasBadge ? shortcutBadge.intrinsicContentSize : .zero

        if showsTitle {
            plusIcon.alphaValue = 1.0
            plusIcon.frame = CGRect(
                x: 10,
                y: floor((bounds.height - iconSize) * 0.5),
                width: iconSize,
                height: iconSize
            )
            let textX = plusIcon.frame.maxX + 6
            var trailingLimit = bounds.width - 10
            if hasBadge && bounds.width >= textX + badgeSize.width + 26 {
                shortcutBadge.frame = CGRect(
                    x: bounds.width - badgeSize.width - 7,
                    y: floor((bounds.height - badgeSize.height) * 0.5),
                    width: badgeSize.width,
                    height: badgeSize.height
                )
                trailingLimit = shortcutBadge.frame.minX - 5
            } else if hasBadge {
                let bw = min(badgeSize.width, max(0, bounds.width - 6))
                shortcutBadge.frame = CGRect(
                    x: floor((bounds.width - bw) * 0.5),
                    y: floor((bounds.height - badgeSize.height) * 0.5),
                    width: bw,
                    height: badgeSize.height
                )
                titleLabel.frame = .zero
                plusIcon.alphaValue = 0.16
                return
            }
            titleLabel.frame = CGRect(
                x: textX,
                y: floor((bounds.height - 15) * 0.5),
                width: max(0, trailingLimit - textX),
                height: 15
            )
        } else {
            plusIcon.alphaValue = hasBadge ? 0.16 : 1.0
            plusIcon.frame = CGRect(
                x: floor((bounds.width - iconSize) * 0.5),
                y: floor((bounds.height - iconSize) * 0.5),
                width: iconSize,
                height: iconSize
            )
            titleLabel.frame = .zero
            if hasBadge {
                let bw = min(badgeSize.width, max(0, bounds.width - 4))
                shortcutBadge.frame = CGRect(
                    x: floor((bounds.width - bw) * 0.5),
                    y: floor((bounds.height - badgeSize.height) * 0.5),
                    width: bw,
                    height: badgeSize.height
                )
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        refreshAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        isPressed = false
        refreshAppearance()
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onClick?()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }
}

// MARK: - Reusable AppKit Cell Views

@MainActor
private final class VerticalHostDividerCellView: NSTableCellView {
    private let leftLine = NSView(frame: .zero)
    private let rightLine = NSView(frame: .zero)
    private let iconView = NSImageView(frame: .zero)
    private let label = NSTextField(labelWithString: "")
    private var topGap: CGFloat = 0

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        wantsLayer = true

        leftLine.wantsLayer = true
        addSubview(leftLine)

        rightLine.wantsLayer = true
        addSubview(rightLine)

        iconView.image = NSImage(systemSymbolName: "network", accessibilityDescription: nil)
        iconView.symbolConfiguration = .init(pointSize: 9, weight: .regular)
        iconView.contentTintColor = .secondaryLabelColor
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingMiddle
        addSubview(label)

        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func configure(host: String, topGap: CGFloat) {
        self.topGap = topGap
        label.stringValue = host
        toolTip = host
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let sep = NSColor.separatorColor.cgColor
            leftLine.layer?.backgroundColor = sep
            rightLine.layer?.backgroundColor = sep
        }
    }

    override func layout() {
        super.layout()
        let contentY = topGap
        let contentH = max(0, bounds.height - topGap)
        let centerY = contentY + floor(contentH * 0.5)
        let margin = AppKitTabRailMetrics.outerHorizontalInset

        let iconW: CGFloat = 10
        let maxTextW = max(20, bounds.width - margin * 2 - 40 - iconW)
        let textW = min(maxTextW, AppKitTabRailMetrics.fullTextFieldWidth(label))
        let groupW = iconW + 4 + textW
        let groupX = floor((bounds.width - groupW) * 0.5)

        iconView.frame = CGRect(x: groupX, y: contentY + floor((contentH - 10) * 0.5), width: iconW, height: 10)
        label.frame = CGRect(x: iconView.frame.maxX + 4, y: contentY + floor((contentH - 13) * 0.5), width: textW, height: 13)

        let leftLineW = max(0, groupX - 6 - margin)
        leftLine.frame = CGRect(x: margin, y: centerY, width: leftLineW, height: 1)

        let rightLineX = label.frame.maxX + 6
        let rightLineW = max(0, bounds.width - margin - rightLineX)
        rightLine.frame = CGRect(x: rightLineX, y: centerY, width: rightLineW, height: 1)
    }
}

@MainActor
private final class VerticalGroupHeaderCellView: NSTableCellView {
    private let pillBackground = NSView(frame: .zero)
    private let chevronView = NSImageView(frame: .zero)
    private let folderIconView = NSImageView(frame: .zero)
    private let titleLabel = NSTextField(labelWithString: "")
    private let branchPillView = NSView(frame: .zero)
    private let branchLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let statusDot = NSView(frame: .zero)
    private let newTabButton = NSButton(frame: .zero)

    private var groupColor: NSColor = AppKitTabRailMetrics.accent
    private var isSubGroup = false
    private var isCollapsed = false
    private var containsSelected = false
    private var isHovered = false
    private var hasCollapsedAttention = false
    private var hasCollapsedWorking = false
    private var tabCount = 0
    private var topGap: CGFloat = 0
    private var insets = VerticalTabRailAppKitView.RowInsets()
    private var onNewTab: (() -> Void)?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        wantsLayer = true

        pillBackground.wantsLayer = true
        pillBackground.layer?.cornerCurve = .continuous
        addSubview(pillBackground)

        chevronView.imageScaling = .scaleProportionallyDown
        pillBackground.addSubview(chevronView)

        folderIconView.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)
        folderIconView.imageScaling = .scaleProportionallyDown
        pillBackground.addSubview(folderIconView)

        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.allowsDefaultTighteningForTruncation = false
        pillBackground.addSubview(titleLabel)

        branchPillView.wantsLayer = true
        branchPillView.layer?.cornerCurve = .continuous
        branchPillView.layer?.cornerRadius = 4
        branchPillView.isHidden = true
        pillBackground.addSubview(branchPillView)

        branchLabel.font = .monospacedSystemFont(ofSize: 9.5, weight: .medium)
        branchLabel.lineBreakMode = .byTruncatingTail
        branchPillView.addSubview(branchLabel)

        countLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        countLabel.alignment = .right
        pillBackground.addSubview(countLabel)

        statusDot.wantsLayer = true
        statusDot.isHidden = true
        pillBackground.addSubview(statusDot)

        newTabButton.bezelStyle = .inline
        newTabButton.isBordered = false
        newTabButton.refusesFirstResponder = true
        newTabButton.wantsLayer = true
        newTabButton.layer?.cornerRadius = 4.5
        newTabButton.layer?.cornerCurve = .continuous
        newTabButton.image = NSImage(
            systemSymbolName: "plus",
            accessibilityDescription: String(localized: "New Tab in This Project")
        )
        newTabButton.symbolConfiguration = .init(pointSize: 9.5, weight: .semibold)
        newTabButton.contentTintColor = .secondaryLabelColor
        newTabButton.toolTip = String(localized: "New Tab in This Project")
        newTabButton.target = self
        newTabButton.action = #selector(handleNewTab(_:))
        newTabButton.isHidden = true
        pillBackground.addSubview(newTabButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func configure(
        group: TabGroup,
        branch: String?,
        isSubGroup: Bool,
        isCollapsed: Bool,
        containsSelected: Bool,
        isHovered: Bool,
        topGap: CGFloat,
        insets: VerticalTabRailAppKitView.RowInsets,
        onNewTab: @escaping () -> Void
    ) {
        self.groupColor = group.nsColor
        self.isSubGroup = isSubGroup
        self.isCollapsed = isCollapsed
        self.containsSelected = containsSelected
        self.isHovered = isHovered
        self.topGap = topGap
        self.insets = insets
        self.onNewTab = onNewTab

        let allTabs = group.allTabs
        self.tabCount = allTabs.count
        self.hasCollapsedAttention = allTabs.contains { tab in
            tab.hasAgentAttention
                || TabRailAgentResolver.effectiveExecutionStatus(
                    for: tab.title,
                    hookExecutionStatus: tab.agentExecutionStatus
                ) == .waiting
        }
        self.hasCollapsedWorking = allTabs.contains { tab in
            TabRailAgentResolver.effectiveExecutionStatus(
                for: tab.title,
                hookExecutionStatus: tab.agentExecutionStatus
            ) == .working
        }

        titleLabel.stringValue = group.label
        countLabel.stringValue = tabCount > 0 ? "\(tabCount)" : ""
        toolTip = group.fullPath.isEmpty ? group.label : group.fullPath

        pillBackground.layer?.cornerRadius = isSubGroup
            ? AppKitTabRailMetrics.subHeaderCornerRadius
            : AppKitTabRailMetrics.headerCornerRadius

        chevronView.image = NSImage(
            systemSymbolName: isCollapsed ? "chevron.right" : "chevron.down",
            accessibilityDescription: isCollapsed
                ? String(localized: "Expand Project")
                : String(localized: "Collapse Project")
        )
        chevronView.symbolConfiguration = .init(pointSize: 8, weight: .semibold)
        folderIconView.symbolConfiguration = .init(pointSize: isSubGroup ? 10.5 : 11.5, weight: .regular)

        updateBranch(branch)
        refreshAppearance()
        needsLayout = true
    }

    func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        refreshAppearance()
        needsLayout = true
    }

    func applySelection(isCollapsed: Bool, containsSelected: Bool) {
        guard self.isCollapsed != isCollapsed || self.containsSelected != containsSelected else { return }
        self.isCollapsed = isCollapsed
        self.containsSelected = containsSelected
        refreshAppearance()
    }

    func updateBranch(_ branch: String?) {
        if let branch, !branch.isEmpty {
            branchLabel.stringValue = branch
            branchPillView.isHidden = false
            branchPillView.toolTip = String(localized: "Current Git branch: \(branch)")
        } else {
            branchLabel.stringValue = ""
            branchPillView.isHidden = true
            branchPillView.toolTip = nil
        }
        needsLayout = true
    }

    @objc private func handleNewTab(_ sender: Any?) {
        onNewTab?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)

            let bgColor: NSColor
            if isCollapsed && containsSelected {
                bgColor = AppKitTabRailMetrics.accent.withAlphaComponent(0.14)
            } else if isHovered {
                bgColor = NSColor.labelColor.withAlphaComponent(0.055)
            } else {
                bgColor = .clear
            }
            pillBackground.layer?.backgroundColor = bgColor.cgColor

            chevronView.contentTintColor = isHovered
                ? .secondaryLabelColor
                : NSColor.secondaryLabelColor.withAlphaComponent(0.65)
            folderIconView.contentTintColor = groupColor

            let titleSize: CGFloat = isSubGroup ? 11.5 : 12
            let titleWeight: NSFont.Weight = (isCollapsed && containsSelected) ? .semibold : .medium
            titleLabel.font = .systemFont(ofSize: titleSize, weight: titleWeight)
            if isSubGroup && !(isCollapsed && containsSelected) {
                titleLabel.textColor = NSColor.labelColor.withAlphaComponent(0.84)
            } else {
                titleLabel.textColor = .labelColor
            }

            branchLabel.textColor = .secondaryLabelColor
            branchPillView.layer?.backgroundColor = TabRailAdaptiveColor.neutralBranchBadgeFillNSColor.cgColor

            countLabel.textColor = NSColor.secondaryLabelColor.withAlphaComponent(0.72)
            newTabButton.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor

            if isHovered {
                newTabButton.isHidden = false
                statusDot.isHidden = true
                countLabel.isHidden = true
            } else if isCollapsed && hasCollapsedAttention {
                newTabButton.isHidden = true
                statusDot.isHidden = false
                statusDot.layer?.cornerRadius = 3
                statusDot.layer?.backgroundColor = TabRailAdaptiveColor.waitingOrangeNSColor.cgColor
                countLabel.isHidden = true
            } else if isCollapsed && hasCollapsedWorking {
                newTabButton.isHidden = true
                statusDot.isHidden = false
                statusDot.layer?.cornerRadius = 2.75
                statusDot.layer?.backgroundColor = TabRailAdaptiveColor.runningGreenNSColor.cgColor
                countLabel.isHidden = true
            } else {
                newTabButton.isHidden = true
                statusDot.isHidden = true
                countLabel.isHidden = tabCount == 0
            }

            CATransaction.commit()
        }
    }

    override func layout() {
        super.layout()
        let contentH = isSubGroup
            ? AppKitTabRailMetrics.subGroupHeaderHeight
            : AppKitTabRailMetrics.groupHeaderHeight
        let pillY = topGap + insets.top
        pillBackground.frame = CGRect(
            x: insets.leading,
            y: pillY,
            width: max(0, bounds.width - insets.leading - insets.trailing),
            height: contentH
        )

        let pb = pillBackground.bounds
        let innerPad = AppKitTabRailMetrics.headerInnerHorizontalInset
        let chevW = AppKitTabRailMetrics.chevronWidth
        chevronView.frame = CGRect(
            x: innerPad,
            y: floor((pb.height - 12) * 0.5),
            width: chevW,
            height: 12
        )

        let iconSize: CGFloat = isSubGroup ? 12 : 13
        folderIconView.frame = CGRect(
            x: chevronView.frame.maxX + 5,
            y: floor((pb.height - iconSize) * 0.5),
            width: iconSize,
            height: iconSize
        )

        var trailingLimit = pb.width - innerPad
        if !newTabButton.isHidden {
            let btnSize: CGFloat = 18
            newTabButton.frame = CGRect(
                x: trailingLimit - btnSize,
                y: floor((pb.height - btnSize) * 0.5),
                width: btnSize,
                height: btnSize
            )
            trailingLimit = newTabButton.frame.minX - 4
        } else if !statusDot.isHidden {
            let dotSize: CGFloat = hasCollapsedAttention ? 6 : 5.5
            statusDot.frame = CGRect(
                x: trailingLimit - dotSize - 2,
                y: floor((pb.height - dotSize) * 0.5),
                width: dotSize,
                height: dotSize
            )
            trailingLimit = statusDot.frame.minX - 4
        } else if !countLabel.isHidden {
            let cw = min(28, AppKitTabRailMetrics.fullTextFieldWidth(countLabel))
            countLabel.frame = CGRect(
                x: trailingLimit - cw - 2,
                y: floor((pb.height - 13) * 0.5),
                width: cw,
                height: 13
            )
            trailingLimit = countLabel.frame.minX - 4
        }

        let titleX = folderIconView.frame.maxX + 5
        let availableW = max(0, trailingLimit - titleX)
        let titleIdeal = AppKitTabRailMetrics.fullTextFieldWidth(titleLabel)

        if !branchPillView.isHidden {
            let branchLabelIdeal = AppKitTabRailMetrics.fullTextFieldWidth(branchLabel)
            let branchIdealPillW = branchLabelIdeal + 6
            let gap: CGFloat = 5
            let titleW: CGFloat
            let pillW: CGFloat

            if titleIdeal + gap + branchIdealPillW <= availableW {
                titleW = titleIdeal
                pillW = branchIdealPillW
            } else {
                let minBranchW: CGFloat = min(branchIdealPillW, 34)
                let maxTitleW = max(42, availableW - gap - minBranchW)
                titleW = min(titleIdeal, maxTitleW)
                pillW = max(0, min(branchIdealPillW, availableW - titleW - gap))
            }

            titleLabel.frame = CGRect(
                x: titleX,
                y: floor((pb.height - 15) * 0.5),
                width: max(0, titleW),
                height: 15
            )
            let pillH: CGFloat = 15
            branchPillView.frame = CGRect(
                x: titleLabel.frame.maxX + gap,
                y: floor((pb.height - pillH) * 0.5),
                width: pillW,
                height: pillH
            )
            branchLabel.frame = CGRect(
                x: 3,
                y: floor((pillH - 12) * 0.5),
                width: max(0, pillW - 6),
                height: 12
            )
        } else {
            titleLabel.frame = CGRect(
                x: titleX,
                y: floor((pb.height - 15) * 0.5),
                width: availableW,
                height: 15
            )
        }
    }
}

/// Focus-weighted split-tab segment width allocator mirroring SwiftUI
/// `TabRow.titleSegments` pixel-for-pixel:
/// - Non-focused panes are bounded to `[52, 72]` (2 panes) or `[20, 42]` (3+ panes)
///   and each truncates independently with `…`.
/// - The focused pane receives layout priority and all remaining horizontal room.
enum AppKitSplitTitleLayout {
    struct SegmentInput: Equatable, Sendable {
        let naturalWidth: CGFloat
        let isFocused: Bool
    }

    struct Result: Equatable, Sendable {
        let segmentFrames: [CGRect]
        let separatorFrames: [CGRect]
    }

    static let spacing: CGFloat = 3
    static let focusedMinWidth: CGFloat = 36

    static func nonFocusedMinWidth(segmentCount: Int) -> CGFloat {
        segmentCount <= 2 ? 52 : 20
    }

    static func nonFocusedMaxWidth(segmentCount: Int) -> CGFloat {
        segmentCount <= 2 ? 72 : 42
    }

    static func computeFrames(
        availableRect: CGRect,
        segments: [SegmentInput],
        separatorWidth: CGFloat
    ) -> Result {
        guard !segments.isEmpty else {
            return Result(segmentFrames: [], separatorFrames: [])
        }
        guard segments.count > 1 else {
            return Result(segmentFrames: [availableRect], separatorFrames: [])
        }

        let count = segments.count
        let separatorCount = count - 1
        let gapCount = (count + separatorCount) - 1
        let chromeWidth = CGFloat(separatorCount) * separatorWidth + CGFloat(gapCount) * spacing
        let budget = max(0, availableRect.width - chromeWidth)

        let nfMin = nonFocusedMinWidth(segmentCount: count)
        let nfMax = nonFocusedMaxWidth(segmentCount: count)
        let focusedIndex = segments.firstIndex(where: \.isFocused) ?? 0

        let nonFocusedIndices = (0..<count).filter { $0 != focusedIndex }
        let nfMins = nonFocusedIndices.map { min(max(0, segments[$0].naturalWidth), nfMin) }
        let nfMaxs = nonFocusedIndices.map { min(max(0, segments[$0].naturalWidth), nfMax) }
        let sumNFMin = nfMins.reduce(0, +)
        let focusedNatural = max(0, segments[focusedIndex].naturalWidth)
        let focusedFloor = min(focusedNatural, focusedMinWidth)

        var widths = Array(repeating: CGFloat(0), count: count)

        if budget <= sumNFMin + focusedFloor {
            let totalWanted = sumNFMin + focusedFloor
            let scale = totalWanted > 0 ? (budget / totalWanted) : 0
            widths[focusedIndex] = floor(focusedFloor * scale)
            for (offset, idx) in nonFocusedIndices.enumerated() {
                widths[idx] = floor(nfMins[offset] * scale)
            }
        } else {
            // 1. Reserve each non-focused segment's minimum width.
            for (offset, idx) in nonFocusedIndices.enumerated() {
                widths[idx] = nfMins[offset]
            }

            // 2. Give the focused segment layout priority over remaining room.
            let focusedRoom = max(0, budget - sumNFMin)
            let focusedWidth = min(max(focusedFloor, focusedNatural), focusedRoom)
            widths[focusedIndex] = focusedWidth

            // 3. Distribute any remaining space to non-focused segments up to
            //    their SwiftUI cap (`72pt` for 2 panes, `42pt` for 3+ panes).
            var leftover = max(0, budget - sumNFMin - focusedWidth)
            if leftover > 0 {
                for (offset, idx) in nonFocusedIndices.enumerated() {
                    guard leftover > 0 else { break }
                    let growCap = max(0, nfMaxs[offset] - widths[idx])
                    guard growCap > 0 else { continue }
                    let grant = min(leftover, growCap)
                    widths[idx] += grant
                    leftover -= grant
                }
            }
        }

        var segmentFrames: [CGRect] = []
        segmentFrames.reserveCapacity(count)
        var separatorFrames: [CGRect] = []
        separatorFrames.reserveCapacity(separatorCount)

        var cursorX = availableRect.minX
        for i in 0..<count {
            if i > 0 {
                cursorX += spacing
                separatorFrames.append(CGRect(
                    x: cursorX,
                    y: availableRect.minY,
                    width: separatorWidth,
                    height: availableRect.height
                ))
                cursorX += separatorWidth + spacing
            }
            let w = max(0, widths[i])
            segmentFrames.append(CGRect(
                x: cursorX,
                y: availableRect.minY,
                width: w,
                height: availableRect.height
            ))
            cursorX += w
        }

        return Result(segmentFrames: segmentFrames, separatorFrames: separatorFrames)
    }
}

@MainActor
final class VerticalTabRowCellView: NSTableCellView {
    private struct DisplaySegment {
        let text: String
        let isFocused: Bool
        let agentSource: String?
        let isVisualAgent: Bool
        let effectiveStatus: AgentTabExecutionStatus?
    }

    private let pillBackground = NSView(frame: .zero)
    private let dashedBorderLayer = CAShapeLayer()
    private let identityBadge = TabRailIdentityBadgeView(style: .expandedRow)
    private let titleLabel = NSTextField(labelWithString: "")
    private var splitSegmentLabels: [NSTextField] = []
    private var splitSeparatorLabels: [NSTextField] = []
    var titleAttributedStringForTesting: NSAttributedString {
        if segments.count <= 1 {
            return titleLabel.attributedStringValue
        }
        return splitSegmentLabels.first?.attributedStringValue ?? titleLabel.attributedStringValue
    }
    var splitSegmentFramesForTesting: [CGRect] {
        splitSegmentLabels.prefix(segments.count).map(\.frame)
    }
    var identityBadgeForTesting: TabRailIdentityBadgeView {
        identityBadge
    }
    private let shortcutBadge = AppKitShortcutKeycapView(style: .inline)
    private let reclaimedPill = NSView(frame: .zero)
    private let reclaimedPillLabel = NSTextField(labelWithString: "")
    private let closeButton = NSButton(frame: .zero)

    private var isSelectedVisual = false
    private var isHovered = false
    private var insets = VerticalTabRailAppKitView.RowInsets()
    private var residencyState: WindowTabsModel.Tab.ResidencyState = .live
    private var tabColor: TerminalTabColor = .none
    private var hasAgentAttention = false
    private var hasBell = false
    private var hasUnseenAgentCompletion = false
    private var leadingAgentSource: String?
    private var leadingIsVisualAgent = false
    private var visualStatus: TabRailVisualStatus = .idle
    private var titleOpacity: Double = 1
    private var segments: [DisplaySegment] = []
    private var hasWorkingSegment = false
    private var lastSpinnerFrameIndex = 0
    private var onClose: (() -> Void)?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        wantsLayer = true

        pillBackground.wantsLayer = true
        pillBackground.layer?.cornerRadius = AppKitTabRailMetrics.rowCornerRadius
        pillBackground.layer?.cornerCurve = .continuous
        addSubview(pillBackground)

        dashedBorderLayer.fillColor = NSColor.clear.cgColor
        dashedBorderLayer.lineWidth = 0.75
        dashedBorderLayer.lineDashPattern = [3, 2.5]
        dashedBorderLayer.isHidden = true
        pillBackground.layer?.addSublayer(dashedBorderLayer)

        pillBackground.addSubview(identityBadge)

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.allowsDefaultTighteningForTruncation = false
        pillBackground.addSubview(titleLabel)

        pillBackground.addSubview(shortcutBadge)

        reclaimedPill.wantsLayer = true
        reclaimedPill.layer?.cornerCurve = .continuous
        reclaimedPill.isHidden = true
        pillBackground.addSubview(reclaimedPill)

        reclaimedPillLabel.font = .systemFont(ofSize: 9, weight: .medium)
        reclaimedPillLabel.alignment = .center
        reclaimedPill.addSubview(reclaimedPillLabel)

        closeButton.bezelStyle = .inline
        closeButton.isBordered = false
        closeButton.refusesFirstResponder = true
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: String(localized: "Close Tab"))
        closeButton.symbolConfiguration = .init(pointSize: 9, weight: .bold)
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(handleClose(_:))
        closeButton.isHidden = true
        pillBackground.addSubview(closeButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func configure(
        tab: WindowTabsModel.Tab,
        groupColor: NSColor?,
        shortcutHint: String?,
        isIndented: Bool,
        isSubGroup: Bool,
        isSelected: Bool,
        isHovered: Bool,
        insets: VerticalTabRailAppKitView.RowInsets,
        spinnerFrameIndex: Int,
        onClose: @escaping () -> Void
    ) {
        self.tabColor = tab.tabColor
        self.residencyState = tab.residencyState
        self.hasAgentAttention = tab.hasAgentAttention
        self.hasBell = tab.hasBell
        self.hasUnseenAgentCompletion = tab.hasUnseenAgentCompletion
        self.titleOpacity = tab.titleOpacity
        self.isSelectedVisual = isSelected
        self.isHovered = isHovered
        self.insets = insets
        self.lastSpinnerFrameIndex = spinnerFrameIndex
        self.onClose = onClose

        self.segments = Self.resolveDisplaySegments(for: tab)
        let combinedExecutionStatus = WindowTabsModel.combinedExecutionStatus(
            segments.map(\.effectiveStatus)
                + [TabRailAgentResolver.effectiveExecutionStatus(
                    for: tab.title,
                    hookExecutionStatus: tab.agentExecutionStatus
                )]
        )
        self.hasWorkingSegment = combinedExecutionStatus == .working
        self.leadingAgentSource = segments.count > 1
            ? (segments.first?.agentSource ?? tab.agentSource)
            : (tab.agentSource ?? segments.first?.agentSource)
        self.leadingIsVisualAgent = segments.count > 1
            ? (segments.first?.isVisualAgent ?? tab.isVisualAgent)
            : (tab.isVisualAgent || segments.first?.isVisualAgent == true)
        self.visualStatus = TabRailVisualStatus.resolve(
            hasAgentAttention: tab.hasAgentAttention,
            hasBell: tab.hasBell,
            hasUnseenAgentCompletion: tab.hasUnseenAgentCompletion,
            executionStatus: combinedExecutionStatus,
            residencyState: tab.residencyState,
            tabColor: tab.tabColor
        )

        if let badgeTitle = tab.residencyState.badgeTitle {
            reclaimedPillLabel.stringValue = badgeTitle
            reclaimedPill.isHidden = false
        } else {
            reclaimedPillLabel.stringValue = ""
            reclaimedPill.isHidden = true
        }

        updateShortcutHint(shortcutHint)
        refreshAppearance()
        needsLayout = true
    }

    private static func resolveDisplaySegments(for tab: WindowTabsModel.Tab) -> [DisplaySegment] {
        if let overrideTitle = (tab.window.windowController as? BaseTerminalController)?
            .titleOverride?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !overrideTitle.isEmpty {
            return [DisplaySegment(
                text: overrideTitle,
                isFocused: true,
                agentSource: tab.agentSource,
                isVisualAgent: tab.isVisualAgent,
                effectiveStatus: TabRailAgentResolver.effectiveExecutionStatus(
                    for: tab.title,
                    hookExecutionStatus: tab.agentExecutionStatus
                )
            )]
        }

        let surfaceTitles = tab.surfaceTitles
        guard surfaceTitles.count > 1 else {
            let singleSource = surfaceTitles.first?.agentSource ?? tab.agentSource
            let singleIsVisual = tab.isVisualAgent || surfaceTitles.first?.isVisualAgent == true
            let singleRawTitle = surfaceTitles.first?.title ?? tab.title
            let singleStatus = TabRailAgentResolver.effectiveExecutionStatus(
                for: singleRawTitle,
                hookExecutionStatus: tab.agentExecutionStatus ?? surfaceTitles.first?.agentExecutionStatus
            )
            return [DisplaySegment(
                text: TabRailAgentResolver.railRowDisplayTitle(
                    tab.title,
                    agentSessionTitle: tab.agentSessionTitle
                ),
                isFocused: true,
                agentSource: singleSource,
                isVisualAgent: singleIsVisual,
                effectiveStatus: singleStatus
            )]
        }

        let focusedID = surfaceTitles.first(where: \.isFocused)?.id ?? surfaceTitles.first?.id
        return surfaceTitles.map { st in
            DisplaySegment(
                text: TabRailAgentResolver.railRowDisplayTitle(
                    st.title,
                    agentSessionTitle: st.agentSessionTitle
                ),
                isFocused: st.id == focusedID,
                agentSource: st.agentSource,
                isVisualAgent: st.isVisualAgent,
                effectiveStatus: TabRailAgentResolver.effectiveExecutionStatus(
                    for: st.title,
                    hookExecutionStatus: st.agentExecutionStatus
                )
            )
        }
    }

    func applySelection(_ selected: Bool) {
        guard isSelectedVisual != selected else { return }
        isSelectedVisual = selected
        refreshAppearance()
    }

    func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        refreshAppearance()
        needsLayout = true
    }

    func updateShortcutHint(_ hint: String?) {
        shortcutBadge.shortcut = hint ?? ""
        needsLayout = true
    }

    func updateWorkingSpinnerFrame(_ frameIndex: Int) {
        guard hasWorkingSegment, frameIndex != lastSpinnerFrameIndex else { return }
        lastSpinnerFrameIndex = frameIndex
        rebuildTitleAttributedString()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)

            // Exact SwiftUI TabRow backgroundColor
            let bgColor: NSColor
            if isSelectedVisual {
                bgColor = AppKitTabRailMetrics.accent.withAlphaComponent(0.13)
            } else {
                switch residencyState {
                case .hibernated:
                    bgColor = NSColor.systemIndigo.withAlphaComponent(isHovered ? 0.11 : 0.045)
                case .restoredDeferred:
                    bgColor = NSColor.labelColor.withAlphaComponent(isHovered ? 0.07 : 0.025)
                case .live:
                    bgColor = isHovered ? NSColor.labelColor.withAlphaComponent(0.065) : .clear
                }
            }
            pillBackground.layer?.backgroundColor = bgColor.cgColor

            // Exact SwiftUI TabRow dashed border ONLY for reclaimed tabs
            switch residencyState {
            case .live:
                dashedBorderLayer.isHidden = true
            case .hibernated:
                dashedBorderLayer.isHidden = false
                let color = isSelectedVisual
                    ? AppKitTabRailMetrics.accent.withAlphaComponent(0.45)
                    : NSColor.systemIndigo.withAlphaComponent(isHovered ? 0.50 : 0.30)
                dashedBorderLayer.strokeColor = color.cgColor
            case .restoredDeferred:
                dashedBorderLayer.isHidden = false
                let color = isSelectedVisual
                    ? AppKitTabRailMetrics.accent.withAlphaComponent(0.45)
                    : NSColor.labelColor.withAlphaComponent(isHovered ? 0.28 : 0.17)
                dashedBorderLayer.strokeColor = color.cgColor
            }

            identityBadge.configure(
                style: .expandedRow,
                agentSource: leadingAgentSource,
                isVisualAgent: leadingIsVisualAgent,
                visualStatus: visualStatus,
                isSelected: isSelectedVisual,
                tabColor: tabColor
            )

            // Reclaimed "Sleeping" pill styling
            if !reclaimedPillLabel.stringValue.isEmpty {
                let isHib = (residencyState == .hibernated)
                reclaimedPillLabel.textColor = isHib ? .systemIndigo : .secondaryLabelColor
                reclaimedPill.layer?.backgroundColor = isHib
                    ? NSColor.systemIndigo.withAlphaComponent(0.13).cgColor
                    : NSColor.labelColor.withAlphaComponent(0.07).cgColor
            }

            closeButton.isHidden = !isHovered
            shortcutBadge.refreshAppearance()
            rebuildTitleAttributedString()
            CATransaction.commit()
        }
    }

    private func ensureSplitTitlePool(segmentCount: Int) {
        while splitSegmentLabels.count < segmentCount {
            let label = NSTextField(labelWithString: "")
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.allowsDefaultTighteningForTruncation = false
            label.isHidden = true
            pillBackground.addSubview(label)
            splitSegmentLabels.append(label)
        }
        let separatorCount = max(0, segmentCount - 1)
        while splitSeparatorLabels.count < separatorCount {
            let sep = NSTextField(labelWithString: "|")
            sep.font = .systemFont(ofSize: 11, weight: .regular)
            sep.textColor = .tertiaryLabelColor
            sep.alignment = .center
            sep.isHidden = true
            pillBackground.addSubview(sep)
            splitSeparatorLabels.append(sep)
        }
    }

    private func inlineSplitIconAttachment(
        for agentSource: String?,
        isFocused: Bool,
        isDark: Bool
    ) -> NSAttributedString {
        let iconSize: CGFloat = 11
        let image: NSImage
        if let agentSource, !agentSource.isEmpty {
            image = AgentBrandIconImage.nsImage(for: agentSource, pointSize: iconSize, isDark: isDark)
        } else {
            let tint = (isSelectedVisual && isFocused)
                ? AdeckHighlight.nsForeground
                : NSColor.secondaryLabelColor.withAlphaComponent(0.75)
            image = AgentBrandIconImage.terminalWireframeImage(
                pointSize: 9.5,
                weight: isFocused ? .medium : .regular,
                tintColor: tint
            )
        }
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(x: 0, y: -1.5, width: iconSize, height: iconSize)
        let result = NSMutableAttributedString(attachment: attachment)
        result.append(NSAttributedString(
            string: " ",
            attributes: [.font: NSFont.systemFont(ofSize: 10, weight: .regular)]
        ))
        return result
    }

    private func attributedSegmentText(
        _ seg: DisplaySegment,
        segmentIndex: Int,
        isSplit: Bool,
        isDark: Bool,
        paragraph: NSParagraphStyle
    ) -> NSAttributedString {
        // Keep semantic dynamic catalog colors (`NSColor.labelColor` / `.secondaryLabelColor`)
        // untouched instead of calling `.withAlphaComponent(...)`, which strips dynamism
        // and bakes Light Mode black when invoked outside a Dark Mode drawing pass.
        let fgColor: NSColor = (isSelectedVisual && seg.isFocused) ? .labelColor : .secondaryLabelColor
        let result = NSMutableAttributedString()

        // Secondary split panes show their own compact brand/terminal glyph inline
        // while segment 0 owns the leading identity badge.
        if isSplit && segmentIndex > 0 {
            result.append(inlineSplitIconAttachment(
                for: seg.agentSource,
                isFocused: seg.isFocused,
                isDark: isDark
            ))
        }

        let emphasized = seg.isFocused && isSplit
        let font = NSFont.systemFont(ofSize: 12, weight: emphasized ? .medium : .regular)
        result.append(NSAttributedString(
            string: seg.text,
            attributes: [
                .font: font,
                .foregroundColor: fgColor,
                .paragraphStyle: paragraph,
            ]
        ))
        return result
    }

    private func rebuildTitleAttributedString() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = TabRailAdaptiveColor.isDarkAppearance(effectiveAppearance)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail

            if segments.count <= 1 {
                titleLabel.isHidden = false
                for label in splitSegmentLabels { label.isHidden = true }
                for sep in splitSeparatorLabels { sep.isHidden = true }
                titleLabel.alphaValue = titleOpacity
                if let only = segments.first {
                    titleLabel.attributedStringValue = attributedSegmentText(
                        only,
                        segmentIndex: 0,
                        isSplit: false,
                        isDark: isDark,
                        paragraph: paragraph
                    )
                } else {
                    titleLabel.attributedStringValue = NSAttributedString()
                }
                return
            }

            titleLabel.isHidden = true
            ensureSplitTitlePool(segmentCount: segments.count)

            for (idx, label) in splitSegmentLabels.enumerated() {
                if idx < segments.count {
                    label.isHidden = false
                    label.alphaValue = titleOpacity
                    label.attributedStringValue = attributedSegmentText(
                        segments[idx],
                        segmentIndex: idx,
                        isSplit: true,
                        isDark: isDark,
                        paragraph: paragraph
                    )
                } else {
                    label.isHidden = true
                }
            }
            let sepCount = segments.count - 1
            for (idx, sep) in splitSeparatorLabels.enumerated() {
                sep.isHidden = idx >= sepCount
                sep.textColor = .tertiaryLabelColor
            }
            needsLayout = true
        }
    }

    @objc private func handleClose(_ sender: Any?) {
        onClose?()
    }

    override func layout() {
        super.layout()
        pillBackground.frame = CGRect(
            x: insets.leading,
            y: insets.top,
            width: max(0, bounds.width - insets.leading - insets.trailing),
            height: AppKitTabRailMetrics.rowHeight
        )

        let pb = pillBackground.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dashedBorderLayer.frame = pb
        if !dashedBorderLayer.isHidden {
            let insetRect = pb.insetBy(dx: 0.375, dy: 0.375)
            dashedBorderLayer.path = CGPath(
                roundedRect: insetRect,
                cornerWidth: AppKitTabRailMetrics.rowCornerRadius - 0.375,
                cornerHeight: AppKitTabRailMetrics.rowCornerRadius - 0.375,
                transform: nil
            )
        }
        CATransaction.commit()

        let badgeW: CGFloat = 18
        let badgeH: CGFloat = 22
        identityBadge.frame = CGRect(
            x: 5,
            y: floor((pb.height - badgeH) * 0.5),
            width: badgeW,
            height: badgeH
        )
        let textX = identityBadge.frame.maxX + 6

        var trailingX = pb.width - 6
        if !closeButton.isHidden {
            let btnSize: CGFloat = 16
            closeButton.frame = CGRect(
                x: pb.width - btnSize - 6,
                y: floor((pb.height - btnSize) * 0.5),
                width: btnSize,
                height: btnSize
            )
            trailingX = closeButton.frame.minX - 6
            shortcutBadge.isHidden = true
            reclaimedPill.isHidden = true
        } else if !shortcutBadge.shortcut.isEmpty {
            shortcutBadge.isHidden = false
            reclaimedPill.isHidden = true
            let sz = shortcutBadge.intrinsicContentSize
            let bw = min(44, sz.width)
            shortcutBadge.frame = CGRect(
                x: pb.width - bw - 5,
                y: floor((pb.height - sz.height) * 0.5),
                width: bw,
                height: sz.height
            )
            trailingX = shortcutBadge.frame.minX - 5
        } else if !reclaimedPillLabel.stringValue.isEmpty {
            shortcutBadge.isHidden = true
            reclaimedPill.isHidden = false
            let pillTextW = AppKitTabRailMetrics.fullTextFieldWidth(reclaimedPillLabel)
            let pillW = pillTextW + 6
            let pillH: CGFloat = 14
            reclaimedPill.frame = CGRect(
                x: pb.width - pillW - 6,
                y: floor((pb.height - pillH) * 0.5),
                width: pillW,
                height: pillH
            )
            reclaimedPill.layer?.cornerRadius = pillH * 0.5
            reclaimedPillLabel.frame = CGRect(x: 0, y: 1, width: pillW, height: pillH - 2)
            trailingX = reclaimedPill.frame.minX - 6
        } else {
            shortcutBadge.isHidden = true
            reclaimedPill.isHidden = true
        }

        let titleRect = CGRect(
            x: textX,
            y: floor((pb.height - 16) * 0.5),
            width: max(0, trailingX - textX),
            height: 16
        )

        if segments.count <= 1 {
            titleLabel.frame = titleRect
        } else {
            let inputs: [AppKitSplitTitleLayout.SegmentInput] = segments.enumerated().map { idx, seg in
                let naturalW = idx < splitSegmentLabels.count
                    ? AppKitTabRailMetrics.fullTextFieldWidth(splitSegmentLabels[idx])
                    : 0
                return AppKitSplitTitleLayout.SegmentInput(
                    naturalWidth: naturalW,
                    isFocused: seg.isFocused
                )
            }
            let sepWidth: CGFloat = splitSeparatorLabels.first
                .map { AppKitTabRailMetrics.fullTextFieldWidth($0) }
                ?? 6
            let layout = AppKitSplitTitleLayout.computeFrames(
                availableRect: titleRect,
                segments: inputs,
                separatorWidth: sepWidth
            )
            for (idx, frame) in layout.segmentFrames.enumerated() where idx < splitSegmentLabels.count {
                splitSegmentLabels[idx].frame = frame
            }
            for (idx, frame) in layout.separatorFrames.enumerated() where idx < splitSeparatorLabels.count {
                splitSeparatorLabels[idx].frame = frame
            }
        }
    }
}

@MainActor
final class VerticalCompactTabCellView: NSTableCellView {
    private let tileView = NSView(frame: .zero)
    private let dashedBorderLayer = CAShapeLayer()
    private let identityBadge = TabRailIdentityBadgeView(style: .compactTile(isSubGroup: false))
    private let statusDot = NSView(frame: .zero)
    private let shortcutBadge = AppKitShortcutKeycapView(style: .compactOverlay)
    private var baseToolTip: String = ""

    var identityBadgeForTesting: TabRailIdentityBadgeView {
        identityBadge
    }

    private var isSelectedVisual = false
    private var isHovered = false
    private var isSubGroup = false
    private var topGap: CGFloat = 0
    private var groupColor: NSColor = AppKitTabRailMetrics.accent
    private var tabColor: TerminalTabColor = .none
    private var residencyState: WindowTabsModel.Tab.ResidencyState = .live
    private var agentSource: String?
    private var isVisualAgent = false
    private var visualStatus: TabRailVisualStatus = .idle
    private var hasAgentAttention = false
    private var agentExecutionStatus: AgentTabExecutionStatus?
    private var hasBell = false
    private var hasUnseenAgentCompletion = false

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        wantsLayer = true

        tileView.wantsLayer = true
        tileView.layer?.cornerCurve = .continuous
        addSubview(tileView)

        dashedBorderLayer.fillColor = NSColor.clear.cgColor
        dashedBorderLayer.lineWidth = 0.9
        dashedBorderLayer.lineDashPattern = [3, 2]
        dashedBorderLayer.isHidden = true
        tileView.layer?.addSublayer(dashedBorderLayer)

        tileView.addSubview(identityBadge)

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = TabRailCompactMetrics.statusDotSize * 0.5
        statusDot.isHidden = true
        tileView.addSubview(statusDot)

        tileView.addSubview(shortcutBadge)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func configure(
        tab: WindowTabsModel.Tab,
        groupColor: NSColor?,
        shortcutHint: String?,
        isSubGroup: Bool,
        isSelected: Bool,
        isHovered: Bool,
        topGap: CGFloat,
        bottomGap: CGFloat
    ) {
        self.groupColor = groupColor ?? AppKitTabRailMetrics.accent
        self.tabColor = tab.tabColor
        self.residencyState = tab.residencyState
        self.agentSource = tab.agentSource
        self.isVisualAgent = tab.isVisualAgent
        self.hasAgentAttention = tab.hasAgentAttention
        self.agentExecutionStatus = TabRailAgentResolver.effectiveExecutionStatus(
            for: tab.title,
            hookExecutionStatus: tab.agentExecutionStatus
        )
        self.hasBell = tab.hasBell
        self.hasUnseenAgentCompletion = tab.hasUnseenAgentCompletion
        self.isSubGroup = isSubGroup
        self.isSelectedVisual = isSelected
        self.isHovered = isHovered
        self.topGap = topGap
        self.visualStatus = TabRailVisualStatus.resolve(
            hasAgentAttention: tab.hasAgentAttention,
            hasBell: tab.hasBell,
            hasUnseenAgentCompletion: tab.hasUnseenAgentCompletion,
            executionStatus: self.agentExecutionStatus,
            residencyState: tab.residencyState,
            tabColor: tab.tabColor
        )

        let cleanTitle = TabRailAgentResolver.railRowDisplayTitle(
            tab.title,
            agentSessionTitle: tab.agentSessionTitle
        )
        if let statusLabel = tab.residencyState.accessibilityStatusLabel {
            baseToolTip = "\(cleanTitle) — \(statusLabel)"
        } else {
            baseToolTip = cleanTitle
        }
        toolTip = baseToolTip

        updateShortcutHint(shortcutHint)
        refreshAppearance()
        needsLayout = true
    }

    func applySelection(_ selected: Bool) {
        guard isSelectedVisual != selected else { return }
        isSelectedVisual = selected
        refreshAppearance()
    }

    func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        refreshAppearance()
    }

    func updateShortcutHint(_ hint: String?) {
        let trimmed = hint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        shortcutBadge.shortcut = trimmed
        identityBadge.alphaValue = trimmed.isEmpty ? 1.0 : 0.18
        toolTip = trimmed.isEmpty
            ? baseToolTip
            : ShortcutTooltipFormatter.tooltip(baseToolTip, shortcut: trimmed)
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)

            let cornerRadius: CGFloat = isSubGroup ? 7 : TabRailCompactMetrics.tileCornerRadius
            tileView.layer?.cornerRadius = cornerRadius

            let fillColor: NSColor
            if isSelectedVisual {
                fillColor = groupColor.withAlphaComponent(TabRailCompactMetrics.selectedFillOpacity)
            } else {
                switch residencyState {
                case .hibernated:
                    fillColor = NSColor.systemIndigo.withAlphaComponent(0.08)
                case .restoredDeferred:
                    fillColor = NSColor.labelColor.withAlphaComponent(0.025)
                case .live:
                    let alpha = isHovered
                        ? TabRailCompactMetrics.hoveredUnselectedFillOpacity
                        : TabRailCompactMetrics.unselectedFillOpacity
                    fillColor = NSColor.labelColor.withAlphaComponent(alpha)
                }
            }
            tileView.layer?.backgroundColor = fillColor.cgColor

            switch residencyState {
            case .live:
                dashedBorderLayer.isHidden = true
                tileView.layer?.borderWidth = isSelectedVisual ? 1 : 0
                tileView.layer?.borderColor = isSelectedVisual
                    ? groupColor.withAlphaComponent(TabRailCompactMetrics.selectedBorderOpacity).cgColor
                    : NSColor.clear.cgColor
            case .hibernated:
                tileView.layer?.borderWidth = 0
                dashedBorderLayer.isHidden = false
                dashedBorderLayer.strokeColor = isSelectedVisual
                    ? groupColor.withAlphaComponent(0.55).cgColor
                    : NSColor.systemIndigo.withAlphaComponent(0.42).cgColor
            case .restoredDeferred:
                tileView.layer?.borderWidth = 0
                dashedBorderLayer.isHidden = false
                dashedBorderLayer.strokeColor = isSelectedVisual
                    ? groupColor.withAlphaComponent(0.55).cgColor
                    : NSColor.labelColor.withAlphaComponent(0.22).cgColor
            }

            identityBadge.configure(
                style: .compactTile(isSubGroup: isSubGroup),
                agentSource: agentSource,
                isVisualAgent: isVisualAgent,
                visualStatus: visualStatus,
                isSelected: isSelectedVisual,
                tabColor: tabColor,
                compactSelectedTint: groupColor
            )

            // When working, the under-icon 3-dot wave on `identityBadge` is the sole
            // running indicator so we avoid duplicating a green status dot.
            switch visualStatus {
            case .attention:
                statusDot.isHidden = false
                statusDot.layer?.backgroundColor = TabRailAdaptiveColor.attentionRedNSColor.cgColor
            case .completed:
                statusDot.isHidden = false
                statusDot.layer?.backgroundColor = TabRailAdaptiveColor.runningGreenNSColor.cgColor
            case .bell:
                statusDot.isHidden = false
                statusDot.layer?.backgroundColor = TabRailAdaptiveColor.bellNSColor.cgColor
            case .hibernated:
                statusDot.isHidden = false
                statusDot.layer?.backgroundColor = NSColor.systemIndigo.cgColor
            case .tabColorAccent:
                if let color = tabColor.adaptiveGroupColor {
                    statusDot.isHidden = false
                    statusDot.layer?.backgroundColor = color.cgColor
                } else {
                    statusDot.isHidden = true
                }
            case .working, .restoredDeferred, .idle:
                statusDot.isHidden = true
            }

            shortcutBadge.refreshAppearance()
            CATransaction.commit()
        }
    }

    override func layout() {
        super.layout()
        let tile: CGFloat = isSubGroup ? 28 : TabRailCompactMetrics.tileSize
        // Leading offset leaves room for the 3pt group bar at x = 6 plus 4pt gap (13pt),
        // with an extra 2pt inner inset when wrapped inside a compact sub-group card.
        let x: CGFloat = isSubGroup ? 15 : 13
        tileView.frame = CGRect(x: x, y: topGap, width: tile, height: tile)

        let tb = tileView.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dashedBorderLayer.frame = tb
        if !dashedBorderLayer.isHidden {
            let r: CGFloat = (isSubGroup ? 7 : TabRailCompactMetrics.tileCornerRadius) - 0.45
            dashedBorderLayer.path = CGPath(
                roundedRect: tb.insetBy(dx: 0.45, dy: 0.45),
                cornerWidth: r,
                cornerHeight: r,
                transform: nil
            )
        }
        CATransaction.commit()

        let badgeDim: CGFloat = isSubGroup ? 22 : 26
        identityBadge.frame = CGRect(
            x: floor((tile - badgeDim) * 0.5),
            y: floor((tile - badgeDim) * 0.5),
            width: badgeDim,
            height: badgeDim
        )
        let dotSize = TabRailCompactMetrics.statusDotSize
        let dotPad: CGFloat = isSubGroup ? 3 : TabRailCompactMetrics.statusDotPadding
        statusDot.frame = CGRect(x: tile - dotSize - dotPad, y: dotPad, width: dotSize, height: dotSize)
        if !shortcutBadge.isHidden {
            let sz = shortcutBadge.intrinsicContentSize
            let bw = min(sz.width, tile + 4)
            shortcutBadge.frame = CGRect(
                x: floor((tile - bw) * 0.5),
                y: floor((tile - sz.height) * 0.5),
                width: bw,
                height: sz.height
            )
        }
    }
}

// MARK: - Static Backdrop & AdeckDaemon Top Section Thin Embed Wrappers

/// Zero-state static SwiftUI backdrop matching original `VerticalTabRail`'s
/// `.ultraThinMaterial` over `LinearGradient([accent 0.035, .underPageBackgroundColor])`.
/// Evaluated once per tab group with zero reactive state so tab switches never trigger diffs.
private struct RailStaticBackdropView: View {
    var body: some View {
        Color.clear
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
private final class RailAdeckDaemonEmbedState: ObservableObject {
    private var lastScopeKey: String?
    weak var anchorWindow: NSWindow? {
        didSet {
            // All tabs in the same native `NSWindowTabGroup` share an identical
            // AdeckDaemon scope key. Only trigger a SwiftUI re-evaluation when
            // moving across tab groups or attaching the initial window — never
            // on ordinary intra-group tab switches.
            let nextScopeKey = AdeckDaemonRailWorkspaceStore.shared.scopeKey(for: anchorWindow)
            if nextScopeKey != lastScopeKey || (oldValue == nil && anchorWindow != nil) {
                lastScopeKey = nextScopeKey
                objectWillChange.send()
            }
        }
    }
    weak var ghostty: Ghostty.App?
    @Published var railWidth: CGFloat = CGFloat(VerticalTabRailLayout.defaultWidth)
}

private final class FlippedRailContainerView: NSView {
    override var isFlipped: Bool { true }
}

private final class RailAutoSizingHostingView<Content: View>: NSHostingView<Content> {
    private(set) var isInLayout = false
    var onIntrinsicSizeChanged: (() -> Void)?
    var onPostLayout: (() -> Void)?

    required init(rootView: Content) {
        super.init(rootView: rootView)
        // Strip inherited window titlebar safe-area insets so `fittingSize` matches
        // the exact SwiftUI content height with zero phantom trailing gap.
        safeAreaRegions = []
    }

    @available(*, unavailable)
    @MainActor @preconcurrency required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        onIntrinsicSizeChanged?()
    }

    override func layout() {
        isInLayout = true
        super.layout()
        isInLayout = false
        onPostLayout?()
    }
}

/// Interactive horizontal hairline divider separating the Bots section and Projects
/// section inside `VerticalTabRailAppKitView`. Mirrors `SidebarResizeDividerNSView`
/// with an 8pt invisible hit strip, `resizeUpDown` cursor, hover/drag highlight,
/// and double-click snap toggle.
private final class RailHorizontalResizeDividerNSView: NSView {
    static let hitHeight: CGFloat = 8

    var isInteractive = true {
        didSet {
            if isInteractive != oldValue {
                isHovered = false
                isDragging = false
                updateHairlineAppearance()
                needsLayout = true
                window?.invalidateCursorRects(for: self)
            }
        }
    }

    var accentColor: NSColor = AdeckHighlight.nsAccent.withAlphaComponent(0.75)
    var hairlineColor: NSColor = NSColor.labelColor.withAlphaComponent(0.065)

    var onDragStateChange: ((Bool) -> Void)?
    var onDragDeltaY: ((CGFloat) -> Void)?
    var onDoubleClick: (() -> Void)?

    private let hairlineLayer = CALayer()
    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false
    private var isDragging = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.addSublayer(hairlineLayer)
        updateHairlineAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isInteractive, !isHidden else { return nil }
        return super.hitTest(point)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let lineHeight: CGFloat = (isInteractive && (isDragging || isHovered)) ? 2 : 1
        let y = floor((bounds.height - lineHeight) * 0.5)
        hairlineLayer.frame = CGRect(x: 0, y: y, width: bounds.width, height: lineHeight)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHairlineAppearance()
    }

    func refreshAppearance() {
        updateHairlineAppearance()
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

    override func resetCursorRects() {
        super.resetCursorRects()
        if isInteractive {
            addCursorRect(bounds, cursor: .resizeUpDown)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard isInteractive else { return }
        isHovered = true
        NSCursor.resizeUpDown.set()
        updateHairlineAppearance()
        needsLayout = true
    }

    override func mouseExited(with event: NSEvent) {
        guard isHovered else { return }
        isHovered = false
        if !isDragging {
            NSCursor.arrow.set()
        }
        updateHairlineAppearance()
        needsLayout = true
    }

    override func mouseDown(with event: NSEvent) {
        guard isInteractive, let superview else { return }
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }

        isDragging = true
        NSCursor.resizeUpDown.set()
        updateHairlineAppearance()
        needsLayout = true
        onDragStateChange?(true)

        let initialY = superview.convert(event.locationInWindow, from: nil).y

        while let nextEvent = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let currentY = superview.convert(nextEvent.locationInWindow, from: nil).y
            let deltaY = currentY - initialY
            switch nextEvent.type {
            case .leftMouseDragged:
                onDragDeltaY?(deltaY)
            case .leftMouseUp:
                onDragDeltaY?(deltaY)
                finishDrag()
                return
            default:
                break
            }
        }
        finishDrag()
    }

    private func finishDrag() {
        guard isDragging else { return }
        isDragging = false
        if !isHovered {
            NSCursor.arrow.set()
        }
        updateHairlineAppearance()
        needsLayout = true
        onDragStateChange?(false)
        window?.invalidateCursorRects(for: self)
    }

    private func updateHairlineAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if isInteractive && isDragging {
                hairlineLayer.backgroundColor = accentColor.cgColor
            } else if isInteractive && isHovered {
                hairlineLayer.backgroundColor = accentColor.withAlphaComponent(0.55).cgColor
            } else {
                hairlineLayer.backgroundColor = hairlineColor.cgColor
            }
            CATransaction.commit()
        }
    }
}

private struct RailAdeckDaemonHeaderWrapper: View {
    @ObservedObject var state: RailAdeckDaemonEmbedState
    @ObservedObject private var railStore = AdeckDaemonRailWorkspaceStore.shared
    let onHoverEntered: () -> Void

    var body: some View {
        AdeckDaemonRailHeaderSection(
            anchorWindow: state.anchorWindow,
            ghostty: state.ghostty,
            resolveAnchorWindow: { [weak state] in state?.anchorWindow }
        )
        .frame(width: max(1, state.railWidth), alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .onHover { hovering in
            if hovering {
                onHoverEntered()
            }
        }
        .sheet(item: $railStore.botSettingsRequest) { request in
            AdeckDaemonBotSettingsSheet(
                bot: request.bot,
                initialTab: request.initialTab,
                onOpenSession: { sessionID in
                    railStore.openSession(
                        sessionID,
                        in: state.anchorWindow,
                        adeckDaemonStore: AdeckDaemonStore.shared
                    )
                },
                onBotSaved: { savedBot in
                    railStore.expandBot(savedBot.id)
                }
            )
        }
    }
}

private struct RailAdeckDaemonBotsListWrapper: View {
    @ObservedObject var state: RailAdeckDaemonEmbedState
    let onHoverEntered: () -> Void

    var body: some View {
        AdeckDaemonRailBotsListSection(
            anchorWindow: state.anchorWindow,
            ghostty: state.ghostty,
            resolveAnchorWindow: { [weak state] in state?.anchorWindow }
        )
        .frame(width: max(1, state.railWidth), alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        // Pin to top-leading within the hosting view's bounds so AppKit frame
        // updates during expand/collapse animations never vertically center-jump.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onHover { hovering in
            if hovering {
                onHoverEntered()
            }
        }
    }
}

private struct RailAdeckDaemonCompactWrapper: View {
    @ObservedObject var state: RailAdeckDaemonEmbedState

    var body: some View {
        AdeckDaemonCompactRailSection(
            anchorWindow: state.anchorWindow,
            ghostty: state.ghostty,
            resolveAnchorWindow: { [weak state] in state?.anchorWindow }
        )
        .frame(width: max(1, state.railWidth), alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct RailAdeckDaemonHistoryWrapper: View {
    @ObservedObject var state: RailAdeckDaemonEmbedState

    var body: some View {
        AdeckDaemonHistoryRailPage(
            anchorWindow: state.anchorWindow,
            ghostty: state.ghostty,
            resolveAnchorWindow: { [weak state] in state?.anchorWindow }
        )
        .environment(\.adeckAutoFocusReassertsOnReappear, false)
    }
}
#endif
