import SwiftUI
import UIKit

// MARK: - Pure Virtualized Transcript Diff & Prepend Helpers

/// Pure, testable helpers for diffing transcript items, detecting upward history
/// prepends, and computing pixel-accurate anchor offsets inside `UICollectionView`.
enum VirtualizedTranscriptDiff {
    /// Defensively deduplicates items by `id` (retaining the latest entry when
    /// duplicates appear) so `NSDiffableDataSourceSnapshot` never traps.
    static func deduplicated<Item: Identifiable>(_ items: [Item]) -> [Item] where Item.ID == String {
        guard items.count > 1 else { return items }
        var seen = Set<String>()
        seen.reserveCapacity(items.count)
        var reversedUnique: [Item] = []
        reversedUnique.reserveCapacity(items.count)
        for item in items.reversed() {
            if seen.insert(item.id).inserted {
                reversedUnique.append(item)
            }
        }
        return reversedUnique.reversed()
    }

    /// Returns `true` when `newIDs` prepended one or more items ahead of the
    /// previous first item `oldIDs.first` (typical upward history pagination).
    static func didPrepend(oldIDs: [String], newIDs: [String]) -> Bool {
        guard let oldFirst = oldIDs.first, newIDs.count > oldIDs.count else {
            return false
        }
        guard let newIndex = newIDs.firstIndex(of: oldFirst) else {
            return false
        }
        return newIndex > 0
    }

    /// Returns IDs present in both `oldByID` and `newItems` whose payload changed,
    /// allowing `UICollectionViewDiffableDataSource.reconfigureItems` to update
    /// only mutated rows (such as the live streaming tail) while leaving all
    /// historical cells untouched.
    static func changedItemIDs<Item: Identifiable & Equatable>(
        oldByID: [String: Item],
        newItems: [Item]
    ) -> [String] where Item.ID == String {
        var changed: [String] = []
        for item in newItems {
            if let old = oldByID[item.id], old != item {
                changed.append(item.id)
            }
        }
        return changed
    }

    /// Minimum duration the top load-earlier spinner remains visible before
    /// revealing newly prepended history so fast P2P loads feel smooth and
    /// deliberate instead of flashing abruptly.
    static let minimumLoadEarlierDisplayDuration: Duration = .seconds(1)

    /// Computes how much longer the load-earlier indicator should remain
    /// visible given the already elapsed fetch/prewarm duration.
    static func remainingLoadEarlierDelay(
        elapsed: Duration,
        minimumDisplayDuration: Duration = minimumLoadEarlierDisplayDuration
    ) -> Duration {
        guard elapsed < minimumDisplayDuration else { return .zero }
        return minimumDisplayDuration - elapsed
    }

    /// Determines whether the current scroll position should trigger automatic
    /// loading of earlier turns. Triggers only once the top loading header is
    /// entering the viewport (or the user pulls down past the top edge) so the
    /// loading spinner is visibly shown before earlier content prepends.
    static func shouldAutoLoadEarlier(
        contentHeight: CGFloat,
        visibleHeight: CGFloat,
        offsetY: CGFloat,
        isPinnedToBottom: Bool,
        isUserScrolling: Bool,
        topThreshold: CGFloat = 32,
        pullDownThreshold: CGFloat = -12
    ) -> Bool {
        if contentHeight > visibleHeight + 1 {
            return (!isPinnedToBottom && offsetY <= topThreshold)
                || (isUserScrolling && offsetY <= pullDownThreshold)
        }
        return isUserScrolling && offsetY <= pullDownThreshold
    }

    /// Computes the viewport Y offset for an anchored cell while ignoring
    /// negative rubber-band overscroll at the top so prepending after a
    /// pull-down never jumps deep into newly inserted turns.
    static func normalizedAnchorViewportOffset(
        anchorMinY: CGFloat,
        contentOffsetY: CGFloat
    ) -> CGFloat {
        anchorMinY - max(0, contentOffsetY)
    }

    /// Computes the clamped vertical scroll offset that keeps an anchored cell's
    /// visual viewport Y (`anchorMinY - contentOffsetY`) unchanged after prepending.
    static func clampedPrependOffset(
        anchorMinY: CGFloat,
        viewportOffset: CGFloat,
        maxOffsetY: CGFloat
    ) -> CGFloat {
        let target = anchorMinY - viewportOffset
        return min(max(0, target), max(0, maxOffsetY))
    }

    /// Maximum distance (pt) from the bottom edge that still counts as pinned
    /// to the bottom for auto-following live streaming updates. Tight enough
    /// that scrolling up slightly cleanly disengages auto-scroll.
    static let defaultBottomPinThreshold: CGFloat = 28

    /// Returns `true` only when the viewport is genuinely at (or within
    /// `threshold` pt of) the bottom of the transcript.
    static func isNearBottom(
        contentHeight: CGFloat,
        visibleHeight: CGFloat,
        contentOffsetY: CGFloat,
        bottomInset: CGFloat = 0,
        threshold: CGFloat = defaultBottomPinThreshold
    ) -> Bool {
        let maxOffsetY = max(0, contentHeight - visibleHeight + bottomInset)
        guard maxOffsetY > 1 else { return true }
        return (maxOffsetY - contentOffsetY) <= threshold
    }
}

// MARK: - UIKit Virtualized Collection View Engine

/// True cell-recycling chat transcript view backed by `UICollectionView` +
/// `UIHostingConfiguration`.
///
/// Key performance guarantees:
/// - **True cell reuse**: only ~10–15 `UICollectionViewCell`s exist in memory
///   regardless of whether 20 or 500+ turns are loaded.
/// - **Zero SwiftUI work during 120Hz scrolling**: scroll tracking runs inside
///   `UIScrollViewDelegate` and only flips the jump-to-bottom button `Bool` on
///   threshold crossings.
/// - **O(1) update skipping**: checks `itemsRevision` before diffing so composer
///   typing, status ticks, and toast banners cost ~0 ms.
/// - **In-place reconfiguration**: only modified items (e.g. active streaming
///   response) reconfigure; historical cells are never recreated.
/// - **Pixel-accurate upward prepend anchoring**: anchors on the topmost visible
///   item ID so loading earlier history never jumps or flashes.
/// - **Keyboard-safe bottom pinning**: tracks `bounds.height` transitions inside
///   `layoutSubviews` without SwiftUI's iOS 18 `LazyVStack` keyboard blank-out.
/// Metadata returned by a transcript row when the user long-presses it, enabling
/// a single collection-level `UILongPressGestureRecognizer` + `UIEditMenuInteraction`
/// instead of attaching a `UIViewRepresentable` anchor to every message bubble.
struct TranscriptContextMenuPayload {
    let copyText: String
    let isMarkdown: Bool
    var fontSize: CGFloat = 15
    var onCopied: (() -> Void)? = nil
}

struct VirtualizedTranscriptCollectionView<
    Item: Identifiable & Equatable,
    HeaderContent: View,
    FooterContent: View,
    EmptyContent: View,
    RowContent: View,
    JumpButton: View
>: View where Item.ID == String {
    let sessionKey: String
    let items: [Item]
    let itemsRevision: UInt64
    let contentFingerprint: String
    let scrollToBottomTrigger: UInt64
    var scrollToItemID: String? = nil
    var scrollToItemTrigger: UInt64 = 0
    let contentPadding: EdgeInsets
    var itemSpacing: CGFloat = 16
    var hasEarlierContent: Bool = false
    var isLoadingEarlier: Bool = false
    var cancelPrependAnchorToken: UInt64 = 0
    var showsHeader: Bool = false
    var headerFingerprint: String = ""
    var showsFooter: Bool = false
    var footerFingerprint: String = ""
    var isScrollLocked: Bool = false
    var isActivelyStreaming: Bool = false
    var reuseClassKey: ((Item) -> Int)? = nil
    var contextMenuPayload: ((Item) -> TranscriptContextMenuPayload?)? = nil
    var onLoadEarlier: (() -> Void)? = nil
    var onTapBackground: (() -> Void)? = nil
    @ViewBuilder let header: () -> HeaderContent
    @ViewBuilder let footer: () -> FooterContent
    @ViewBuilder let emptyContent: () -> EmptyContent
    @ViewBuilder let rowContent: (Item) -> RowContent
    @ViewBuilder let jumpButton: (@escaping () -> Void) -> JumpButton

    @State private var showJumpButton = false
    @State private var localScrollToBottomTrigger: UInt64 = 0

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if items.isEmpty && !showsHeader && !showsFooter {
                ScrollView {
                    emptyContent()
                        .padding(contentPadding)
                        .frame(maxWidth: .infinity)
                }
                .scrollDisabled(isScrollLocked)
                .contentShape(Rectangle())
                .onTapGesture {
                    onTapBackground?()
                }
                .scrollDismissesKeyboard(.interactively)
            } else {
                TranscriptCollectionViewRepresentable(
                    sessionKey: sessionKey,
                    items: items,
                    itemsRevision: itemsRevision,
                    contentFingerprint: contentFingerprint,
                    scrollToBottomTrigger: scrollToBottomTrigger &+ localScrollToBottomTrigger,
                    scrollToItemID: scrollToItemID,
                    scrollToItemTrigger: scrollToItemTrigger,
                    contentPadding: contentPadding,
                    itemSpacing: itemSpacing,
                    hasEarlierContent: hasEarlierContent,
                    isLoadingEarlier: isLoadingEarlier,
                    cancelPrependAnchorToken: cancelPrependAnchorToken,
                    showsHeader: showsHeader,
                    headerFingerprint: headerFingerprint,
                    showsFooter: showsFooter,
                    footerFingerprint: footerFingerprint,
                    isScrollLocked: isScrollLocked,
                    isActivelyStreaming: isActivelyStreaming,
                    showJumpButton: showJumpButton,
                    reuseClassKey: reuseClassKey,
                    contextMenuPayload: contextMenuPayload,
                    onLoadEarlier: onLoadEarlier,
                    onTapBackground: onTapBackground,
                    onShowJumpButtonChanged: { visible in
                        if showJumpButton != visible {
                            withAnimation(.easeOut(duration: 0.16)) {
                                showJumpButton = visible
                            }
                        }
                    },
                    header: header,
                    footer: footer,
                    rowContent: rowContent
                )
            }

            if showJumpButton && !items.isEmpty {
                jumpButton {
                    withAnimation(.easeOut(duration: 0.16)) {
                        showJumpButton = false
                    }
                    localScrollToBottomTrigger &+= 1
                }
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .onChange(of: sessionKey) { _, _ in
            showJumpButton = false
        }
        .onChange(of: scrollToBottomTrigger) { _, _ in
            if showJumpButton {
                withAnimation(.easeOut(duration: 0.16)) {
                    showJumpButton = false
                }
            }
        }
    }
}

// MARK: - Layout-Aware UICollectionView Subclass

private final class TranscriptCollectionView: UICollectionView {
    var onBoundsSizeChanged: ((CGSize, CGSize) -> Void)?
    var onContentSizeChanged: ((CGSize) -> Void)?

    private var lastBoundsSize: CGSize = .zero
    private var lastContentSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        let currentBounds = bounds.size
        if abs(currentBounds.width - lastBoundsSize.width) > 0.5
            || abs(currentBounds.height - lastBoundsSize.height) > 0.5 {
            let old = lastBoundsSize
            lastBoundsSize = currentBounds
            onBoundsSizeChanged?(old, currentBounds)
        }
        let currentContent = contentSize
        if abs(currentContent.height - lastContentSize.height) > 0.5
            || abs(currentContent.width - lastContentSize.width) > 0.5 {
            lastContentSize = currentContent
            onContentSizeChanged?(currentContent)
        }
    }
}

// MARK: - UIViewRepresentable Bridge

private struct TranscriptCollectionViewRepresentable<
    Item: Identifiable & Equatable,
    HeaderContent: View,
    FooterContent: View,
    RowContent: View
>: UIViewRepresentable where Item.ID == String {
    let sessionKey: String
    let items: [Item]
    let itemsRevision: UInt64
    let contentFingerprint: String
    let scrollToBottomTrigger: UInt64
    let scrollToItemID: String?
    let scrollToItemTrigger: UInt64
    let contentPadding: EdgeInsets
    let itemSpacing: CGFloat
    let hasEarlierContent: Bool
    let isLoadingEarlier: Bool
    let cancelPrependAnchorToken: UInt64
    let showsHeader: Bool
    let headerFingerprint: String
    let showsFooter: Bool
    let footerFingerprint: String
    let isScrollLocked: Bool
    let isActivelyStreaming: Bool
    let showJumpButton: Bool
    let reuseClassKey: ((Item) -> Int)?
    let contextMenuPayload: ((Item) -> TranscriptContextMenuPayload?)?
    let onLoadEarlier: (() -> Void)?
    let onTapBackground: (() -> Void)?
    let onShowJumpButtonChanged: (Bool) -> Void
    let header: () -> HeaderContent
    let footer: () -> FooterContent
    let rowContent: (Item) -> RowContent

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> TranscriptCollectionView {
        let coordinator = context.coordinator
        let layout = Self.makeLayout(
            contentPadding: contentPadding,
            itemSpacing: itemSpacing,
            estimatedRowHeightProvider: { [weak coordinator] in
                coordinator?.estimatedRowHeight ?? 110
            }
        )
        let collectionView = TranscriptCollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        collectionView.showsVerticalScrollIndicator = true
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.keyboardDismissMode = .interactive
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints
        collectionView.isScrollEnabled = !isScrollLocked
        collectionView.delegate = coordinator

        let backgroundTap = UITapGestureRecognizer(
            target: coordinator,
            action: #selector(Coordinator.handleBackgroundTap(_:))
        )
        backgroundTap.name = "AdeckTranscriptBackgroundTap"
        backgroundTap.cancelsTouchesInView = false
        backgroundTap.delaysTouchesBegan = false
        backgroundTap.delaysTouchesEnded = false
        backgroundTap.delegate = coordinator
        collectionView.addGestureRecognizer(backgroundTap)

        // Single collection-level long-press recognizer + edit menu interaction
        // replaces per-bubble UIViewRepresentable menu anchors across all cells.
        let longPress = UILongPressGestureRecognizer(
            target: coordinator,
            action: #selector(Coordinator.handleCollectionLongPress(_:))
        )
        longPress.name = InPlaceMessageMenuAnchorView.longPressRecognizerName
        longPress.minimumPressDuration = 0.36
        longPress.allowableMovement = 12
        longPress.delaysTouchesBegan = false
        longPress.delaysTouchesEnded = false
        longPress.cancelsTouchesInView = true
        longPress.delegate = coordinator
        collectionView.addGestureRecognizer(longPress)
        coordinator.registerGestureRecognizers(backgroundTap: backgroundTap, longPress: longPress)

        coordinator.attach(to: collectionView)
        coordinator.applyUpdate(from: self, isInitial: true)
        return collectionView
    }

    func updateUIView(_ uiView: TranscriptCollectionView, context: Context) {
        let shouldEnableScroll = !isScrollLocked
        if uiView.isScrollEnabled != shouldEnableScroll {
            uiView.isScrollEnabled = shouldEnableScroll
            if isScrollLocked {
                // Immediately arrest inertial vertical scrolling when the drawer opens.
                uiView.setContentOffset(uiView.contentOffset, animated: false)
            }
        }
        context.coordinator.applyUpdate(from: self, isInitial: false)
    }

    private static func makeLayout(
        contentPadding: EdgeInsets,
        itemSpacing: CGFloat,
        estimatedRowHeightProvider: @escaping @MainActor () -> CGFloat
    ) -> UICollectionViewCompositionalLayout {
        UICollectionViewCompositionalLayout { sectionIndex, _ in
            let estimatedHeight: CGFloat = sectionIndex == 1
                ? MainActor.assumeIsolated { estimatedRowHeightProvider() }
                : 44
            let itemSize = NSCollectionLayoutSize(
                widthDimension: .fractionalWidth(1.0),
                heightDimension: .estimated(estimatedHeight)
            )
            let item = NSCollectionLayoutItem(layoutSize: itemSize)
            let group = NSCollectionLayoutGroup.vertical(layoutSize: itemSize, subitems: [item])
            let section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = sectionIndex == 1 ? itemSpacing : 0
            switch sectionIndex {
            case 0:
                section.contentInsets = NSDirectionalEdgeInsets(
                    top: contentPadding.top,
                    leading: contentPadding.leading,
                    bottom: 0,
                    trailing: contentPadding.trailing
                )
            case 1:
                section.contentInsets = NSDirectionalEdgeInsets(
                    top: 0,
                    leading: contentPadding.leading,
                    bottom: 0,
                    trailing: contentPadding.trailing
                )
            default:
                section.contentInsets = NSDirectionalEdgeInsets(
                    top: 8,
                    leading: contentPadding.leading,
                    bottom: contentPadding.bottom,
                    trailing: contentPadding.trailing
                )
            }
            return section
        }
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject,
        UICollectionViewDelegate,
        UIGestureRecognizerDelegate,
        UIEditMenuInteractionDelegate
    {
        private static var headerItemID: String { "__adeck_transcript_header__" }
        private static var footerItemID: String { "__adeck_transcript_footer__" }
        private static var topSpacerItemID: String { "__adeck_transcript_top_pad__" }
        private static var bottomSpacerItemID: String { "__adeck_transcript_bottom_pad__" }
        private static var reuseBucketCount: Int { 8 }

        private struct ActiveInlineSelection {
            let itemID: String
            let payload: TranscriptContextMenuPayload
            let trigger: InPlaceSelectionTrigger
        }

        private var parent: TranscriptCollectionViewRepresentable
        private weak var collectionView: TranscriptCollectionView?
        private weak var backgroundTapRecognizer: UITapGestureRecognizer?
        private weak var longPressRecognizer: UILongPressGestureRecognizer?
        private var editMenuInteraction: UIEditMenuInteraction?
        private var dataSource: UICollectionViewDiffableDataSource<Int, String>?

        private var lastSessionKey = ""
        private var lastItemsRevision: UInt64 = 0
        private var lastContentFingerprint = ""
        private var lastHeaderFingerprint = ""
        private var lastFooterFingerprint = ""
        private var lastShowsHeader = false
        private var lastShowsFooter = false
        private var lastScrollToBottomTrigger: UInt64 = 0
        private var lastScrollToItemTrigger: UInt64 = 0
        private var lastCancelPrependToken: UInt64 = 0

        private var itemsByID: [String: Item] = [:]
        private var orderedIDs: [String] = []

        // Measured cell height cache keyed by item ID (invalidated on width bucket change)
        // so CompositionalLayout uses realistic row estimates during fast scrolls.
        private var measuredHeightsByID: [String: CGFloat] = [:]
        private var measuredHeightSum: CGFloat = 0
        private var measuredWidthBucket: Int = 0

        var estimatedRowHeight: CGFloat {
            guard !measuredHeightsByID.isEmpty else { return 110 }
            let average = measuredHeightSum / CGFloat(measuredHeightsByID.count)
            return min(max(average, 48), 360)
        }

        private var isPinnedToBottom = true
        private var isUserScrolling = false
        private var hasPerformedInitialBottomScroll = false
        private var initialPinDeadline: Date?
        // Only auto-pin on `onContentSizeChanged` when a programmatic/streaming/layout
        // change authorized it — preventing scroll-yank when the user taps to expand
        // a bottom tool group, changed-files card, or long user bubble.
        private var allowAutoPinUntil: Date = .distantPast
        private var awaitingPrependAnchor = false
        private var activePrependAnchor: (id: String, viewportOffset: CGFloat, deadline: Date)?
        private var suppressAutoLoadUntil: Date = .distantPast
        private var lastPublishedShowJumpButton = false
        private var pendingJumpButtonPublish = false
        private var isProgrammaticScroll = false
        private var isAnimatedProgrammaticScroll = false
        private var animatedScrollGeneration: UInt64 = 0

        private var pendingMenuTarget: (itemID: String, payload: TranscriptContextMenuPayload, cellPoint: CGPoint, relativeY: CGFloat)?
        private var activeInlineSelection: ActiveInlineSelection?

        init(parent: TranscriptCollectionViewRepresentable) {
            self.parent = parent
        }

        func registerGestureRecognizers(
            backgroundTap: UITapGestureRecognizer,
            longPress: UILongPressGestureRecognizer
        ) {
            self.backgroundTapRecognizer = backgroundTap
            self.longPressRecognizer = longPress
        }

        func attach(to collectionView: TranscriptCollectionView) {
            self.collectionView = collectionView

            let menuInteraction = UIEditMenuInteraction(delegate: self)
            collectionView.addInteraction(menuInteraction)
            self.editMenuInteraction = menuInteraction

            let headerReg = UICollectionView.CellRegistration<UICollectionViewCell, String> { [weak self] cell, _, _ in
                guard let self else { return }
                cell.backgroundConfiguration = .clear()
                cell.contentConfiguration = UIHostingConfiguration {
                    self.parent.header()
                }
                .margins(.all, 0)
                .background(.clear)
            }

            let configureRowCell: UICollectionView.CellRegistration<UICollectionViewCell, String>.Handler = { [weak self] cell, _, itemID in
                guard let self else { return }
                cell.backgroundConfiguration = .clear()
                if let selection = self.activeInlineSelection, selection.itemID == itemID {
                    let colorScheme: ColorScheme = (self.collectionView?.traitCollection.userInterfaceStyle == .dark) ? .dark : .light
                    cell.contentConfiguration = UIHostingConfiguration {
                        InPlaceMessageSelectionContainer(
                            rawText: selection.payload.copyText,
                            isMarkdown: selection.payload.isMarkdown,
                            fontSize: selection.payload.fontSize,
                            trigger: selection.trigger,
                            colorScheme: colorScheme,
                            onCopied: { [weak self] in
                                selection.payload.onCopied?()
                                self?.endInlineSelection(for: itemID)
                            },
                            onEndSelection: { [weak self] in
                                self?.endInlineSelection(for: itemID)
                            }
                        )
                    }
                    .margins(.all, 0)
                    .background(.clear)
                } else if let item = self.itemsByID[itemID] {
                    cell.contentConfiguration = UIHostingConfiguration {
                        self.parent.rowContent(item)
                    }
                    .margins(.all, 0)
                    .background(.clear)
                } else {
                    cell.contentConfiguration = nil
                }
                cell.contentView.invalidateIntrinsicContentSize()
            }

            // Heterogeneous CellRegistration pool (8 buckets) ensures UIKit recycles
            // user bubbles into user bubbles, prose into prose, tool cards into tool cards,
            // avoiding SwiftUI view-graph teardown churn during scrolling.
            let rowRegs: [UICollectionView.CellRegistration<UICollectionViewCell, String>] = (0..<Self.reuseBucketCount).map { _ in
                UICollectionView.CellRegistration<UICollectionViewCell, String>(handler: configureRowCell)
            }

            let footerReg = UICollectionView.CellRegistration<UICollectionViewCell, String> { [weak self] cell, _, _ in
                guard let self else { return }
                cell.backgroundConfiguration = .clear()
                cell.contentConfiguration = UIHostingConfiguration {
                    self.parent.footer()
                }
                .margins(.all, 0)
                .background(.clear)
            }

            let spacerReg = UICollectionView.CellRegistration<UICollectionViewCell, String> { cell, _, _ in
                cell.backgroundConfiguration = .clear()
                cell.contentConfiguration = UIHostingConfiguration {
                    Color.clear.frame(height: 1)
                }
                .margins(.all, 0)
                .background(.clear)
            }

            dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: collectionView) { [weak self] cv, indexPath, identifier in
                switch indexPath.section {
                case 0:
                    if identifier == Self.headerItemID {
                        return cv.dequeueConfiguredReusableCell(using: headerReg, for: indexPath, item: identifier)
                    }
                    return cv.dequeueConfiguredReusableCell(using: spacerReg, for: indexPath, item: identifier)
                case 1:
                    let bucket: Int
                    if let self,
                       let item = self.itemsByID[identifier],
                       let keyFn = self.parent.reuseClassKey {
                        bucket = abs(keyFn(item)) % Self.reuseBucketCount
                    } else {
                        bucket = 0
                    }
                    return cv.dequeueConfiguredReusableCell(using: rowRegs[bucket], for: indexPath, item: identifier)
                default:
                    if identifier == Self.footerItemID {
                        return cv.dequeueConfiguredReusableCell(using: footerReg, for: indexPath, item: identifier)
                    }
                    return cv.dequeueConfiguredReusableCell(using: spacerReg, for: indexPath, item: identifier)
                }
            }

            collectionView.onBoundsSizeChanged = { [weak self] oldSize, newSize in
                guard let self else { return }
                let widthBucket = Int(newSize.width.rounded())
                if widthBucket != self.measuredWidthBucket {
                    self.measuredWidthBucket = widthBucket
                    self.measuredHeightsByID.removeAll(keepingCapacity: true)
                    self.measuredHeightSum = 0
                }
                guard abs(oldSize.height - newSize.height) > 0.5 else { return }
                self.allowAutoPinUntil = Date().addingTimeInterval(0.45)
                if !self.hasPerformedInitialBottomScroll && newSize.height > 1 && !self.orderedIDs.isEmpty {
                    self.hasPerformedInitialBottomScroll = true
                    self.isPinnedToBottom = true
                    self.initialPinDeadline = Date().addingTimeInterval(0.35)
                    self.scrollToBottom(animated: false)
                    self.publishJumpButtonIfNeeded()
                } else if self.isPinnedToBottom && !self.isUserScrolling {
                    self.pinToBottomOffsetImmediately()
                }
            }

            collectionView.onContentSizeChanged = { [weak self] _ in
                guard let self, !self.isProgrammaticScroll, !self.isAnimatedProgrammaticScroll else { return }
                if let collectionView = self.collectionView,
                   self.maintainActivePrependAnchorIfNeeded(in: collectionView) {
                    self.publishJumpButtonIfNeeded()
                    return
                }
                let now = Date()
                let canAutoPin = self.parent.isActivelyStreaming
                    || now <= self.allowAutoPinUntil
                    || (self.initialPinDeadline.map { now <= $0 } ?? false)
                if canAutoPin && self.isPinnedToBottom && !self.isUserScrolling && !self.awaitingPrependAnchor {
                    self.pinToBottomOffsetImmediately()
                } else if let collectionView = self.collectionView, !self.isUserScrolling {
                    self.isPinnedToBottom = self.isNearBottom(collectionView)
                }
                self.publishJumpButtonIfNeeded()
            }
        }

        func applyUpdate(from next: TranscriptCollectionViewRepresentable, isInitial: Bool) {
            let previousParent = parent
            parent = next

            guard let collectionView, let dataSource else { return }

            let sessionChanged = isInitial || (next.sessionKey != lastSessionKey)
            if sessionChanged {
                lastSessionKey = next.sessionKey
                hasPerformedInitialBottomScroll = false
                isPinnedToBottom = true
                isUserScrolling = false
                isAnimatedProgrammaticScroll = false
                animatedScrollGeneration &+= 1
                awaitingPrependAnchor = false
                activePrependAnchor = nil
                initialPinDeadline = Date().addingTimeInterval(0.35)
                allowAutoPinUntil = Date().addingTimeInterval(0.45)
                suppressAutoLoadUntil = Date().addingTimeInterval(0.25)
                lastItemsRevision = 0
                lastContentFingerprint = ""
                itemsByID.removeAll(keepingCapacity: true)
                orderedIDs.removeAll(keepingCapacity: true)
                measuredHeightsByID.removeAll(keepingCapacity: true)
                measuredHeightSum = 0
                activeInlineSelection = nil
                pendingMenuTarget = nil
                editMenuInteraction?.dismissMenu()
                publishJumpButtonIfNeeded(deferred: true)
            }

            if next.cancelPrependAnchorToken != lastCancelPrependToken {
                lastCancelPrependToken = next.cancelPrependAnchorToken
                awaitingPrependAnchor = false
            }

            if !previousParent.isLoadingEarlier && next.isLoadingEarlier {
                awaitingPrependAnchor = true
                isPinnedToBottom = false
            }

            let explicitScrollRequested = next.scrollToBottomTrigger != lastScrollToBottomTrigger
            if explicitScrollRequested {
                lastScrollToBottomTrigger = next.scrollToBottomTrigger
                isUserScrolling = false
                awaitingPrependAnchor = false
                activePrependAnchor = nil
                allowAutoPinUntil = Date().addingTimeInterval(0.55)
            }

            let explicitItemScrollRequested = next.scrollToItemTrigger != lastScrollToItemTrigger
                && next.scrollToItemID != nil
            if explicitItemScrollRequested {
                lastScrollToItemTrigger = next.scrollToItemTrigger
                isUserScrolling = false
                isPinnedToBottom = false
                awaitingPrependAnchor = false
                activePrependAnchor = nil
            }

            let itemsChanged = sessionChanged
                || next.itemsRevision != lastItemsRevision
                || next.contentFingerprint != lastContentFingerprint
            let headerChanged = sessionChanged
                || next.showsHeader != lastShowsHeader
                || next.headerFingerprint != lastHeaderFingerprint
            let footerChanged = sessionChanged
                || next.showsFooter != lastShowsFooter
                || next.footerFingerprint != lastFooterFingerprint

            if !itemsChanged && !headerChanged && !footerChanged {
                if explicitItemScrollRequested,
                   let targetID = next.scrollToItemID,
                   let indexPath = dataSource.indexPath(for: targetID) {
                    collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: true)
                    publishJumpButtonIfNeeded(deferred: true)
                } else if explicitScrollRequested {
                    isPinnedToBottom = true
                    scrollToBottom(animated: true)
                    publishJumpButtonIfNeeded(deferred: true)
                }
                return
            }

            let oldItemsByID = itemsByID
            let oldOrderedIDs = orderedIDs

            let dedupedItems = VirtualizedTranscriptDiff.deduplicated(next.items)
            let newOrderedIDs = dedupedItems.map(\.id)
            var newItemsByID: [String: Item] = Dictionary(minimumCapacity: dedupedItems.count)
            for item in dedupedItems {
                newItemsByID[item.id] = item
            }

            let didPrepend = !sessionChanged
                && VirtualizedTranscriptDiff.didPrepend(oldIDs: oldOrderedIDs, newIDs: newOrderedIDs)

            // Capture topmost visible anchor item BEFORE mutating the snapshot when prepending.
            let prependAnchor: (id: String, viewportOffset: CGFloat)? = didPrepend
                ? captureTopVisibleEntryAnchor(in: collectionView)
                : nil

            let changedIDs: [String]
            if itemsChanged {
                if next.contentFingerprint != lastContentFingerprint && !sessionChanged {
                    // Global rendering environment (e.g. workingDirectory) changed: reconfigure all existing items.
                    let existingSet = Set(oldOrderedIDs)
                    changedIDs = newOrderedIDs.filter { existingSet.contains($0) }
                } else {
                    changedIDs = VirtualizedTranscriptDiff.changedItemIDs(
                        oldByID: oldItemsByID,
                        newItems: dedupedItems
                    )
                }
            } else {
                changedIDs = []
            }

            itemsByID = newItemsByID
            orderedIDs = newOrderedIDs
            if let selection = activeInlineSelection, newItemsByID[selection.itemID] == nil {
                activeInlineSelection = nil
            }
            if itemsChanged || footerChanged {
                allowAutoPinUntil = Date().addingTimeInterval(0.45)
            }
            lastItemsRevision = next.itemsRevision
            lastContentFingerprint = next.contentFingerprint
            let prevShowsHeader = lastShowsHeader
            let prevShowsFooter = lastShowsFooter
            lastShowsHeader = next.showsHeader
            lastHeaderFingerprint = next.headerFingerprint
            lastShowsFooter = next.showsFooter
            lastFooterFingerprint = next.footerFingerprint

            var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
            snapshot.appendSections([0, 1, 2])
            if next.showsHeader {
                snapshot.appendItems([Self.headerItemID], toSection: 0)
            } else {
                snapshot.appendItems([Self.topSpacerItemID], toSection: 0)
            }
            snapshot.appendItems(newOrderedIDs, toSection: 1)
            if next.showsFooter {
                snapshot.appendItems([Self.footerItemID], toSection: 2)
            } else {
                snapshot.appendItems([Self.bottomSpacerItemID], toSection: 2)
            }

            var toReconfigure = changedIDs
            if headerChanged && next.showsHeader && prevShowsHeader && !sessionChanged {
                toReconfigure.append(Self.headerItemID)
            }
            if footerChanged && next.showsFooter && prevShowsFooter && !sessionChanged {
                toReconfigure.append(Self.footerItemID)
            }
            if !toReconfigure.isEmpty {
                snapshot.reconfigureItems(toReconfigure)
            }

            UIView.performWithoutAnimation {
                dataSource.apply(snapshot, animatingDifferences: false)
                if !toReconfigure.isEmpty {
                    let reconfiguredPaths = toReconfigure.compactMap { dataSource.indexPath(for: $0) }
                    if !reconfiguredPaths.isEmpty {
                        for ip in reconfiguredPaths {
                            collectionView.cellForItem(at: ip)?.contentView.invalidateIntrinsicContentSize()
                        }
                        let invalidation = UICollectionViewLayoutInvalidationContext()
                        invalidation.invalidateItems(at: reconfiguredPaths)
                        collectionView.collectionViewLayout.invalidateLayout(with: invalidation)
                        collectionView.layoutIfNeeded()
                    }
                }
            }

            if didPrepend {
                awaitingPrependAnchor = false
                suppressAutoLoadUntil = Date().addingTimeInterval(0.45)
                if explicitScrollRequested || (isPinnedToBottom && !isUserScrolling) {
                    activePrependAnchor = nil
                    isPinnedToBottom = true
                    scrollToBottom(animated: explicitScrollRequested)
                } else if let prependAnchor, let newIndexPath = dataSource.indexPath(for: prependAnchor.id) {
                    restorePrependAnchor(
                        id: prependAnchor.id,
                        indexPath: newIndexPath,
                        viewportOffset: prependAnchor.viewportOffset,
                        in: collectionView
                    )
                    isPinnedToBottom = false
                } else {
                    isPinnedToBottom = false
                }
                publishJumpButtonIfNeeded(deferred: true)
                return
            }

            if explicitItemScrollRequested,
               let targetID = next.scrollToItemID,
               let indexPath = dataSource.indexPath(for: targetID) {
                hasPerformedInitialBottomScroll = true
                isPinnedToBottom = false
                collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: true)
                publishJumpButtonIfNeeded(deferred: true)
                return
            }

            if explicitScrollRequested {
                isPinnedToBottom = true
                scrollToBottom(animated: true)
                publishJumpButtonIfNeeded(deferred: true)
                return
            }

            if !hasPerformedInitialBottomScroll && !newOrderedIDs.isEmpty {
                isPinnedToBottom = true
                initialPinDeadline = Date().addingTimeInterval(0.35)
                if collectionView.bounds.height > 1 {
                    hasPerformedInitialBottomScroll = true
                    scrollToBottom(animated: false)
                }
                publishJumpButtonIfNeeded(deferred: true)
                return
            }

            if isPinnedToBottom && !isUserScrolling && itemsChanged {
                scrollToBottom(animated: false)
            }
            publishJumpButtonIfNeeded(deferred: true)
        }

        @objc func handleBackgroundTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            parent.onTapBackground?()
        }

        @objc func handleCollectionLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began,
                  let collectionView,
                  collectionView.window != nil,
                  !collectionView.isDragging,
                  !collectionView.isDecelerating,
                  activeInlineSelection == nil,
                  let payloadProvider = parent.contextMenuPayload else { return }

            let pointInCV = recognizer.location(in: collectionView)
            guard let indexPath = collectionView.indexPathForItem(at: pointInCV),
                  indexPath.section == 1,
                  let itemID = dataSource?.itemIdentifier(for: indexPath),
                  let item = itemsByID[itemID],
                  let payload = payloadProvider(item),
                  payload.copyText.hasNonWhitespaceContent else {
                return
            }

            let cellPoint: CGPoint
            let relativeY: CGFloat
            if let cell = collectionView.cellForItem(at: indexPath), cell.bounds.height > 0 {
                cellPoint = recognizer.location(in: cell)
                relativeY = min(max(cellPoint.y / cell.bounds.height, 0), 1)
            } else {
                cellPoint = .zero
                relativeY = 0
            }

            pendingMenuTarget = (
                itemID: itemID,
                payload: payload,
                cellPoint: cellPoint,
                relativeY: relativeY
            )
            MobileHaptics.medium()
            editMenuInteraction?.dismissMenu()
            let config = UIEditMenuConfiguration(identifier: nil, sourcePoint: pointInCV)
            editMenuInteraction?.presentEditMenu(with: config)
        }

        private func beginInlineSelection(
            itemID: String,
            payload: TranscriptContextMenuPayload,
            trigger: InPlaceSelectionTrigger
        ) {
            let previousID = activeInlineSelection?.itemID
            activeInlineSelection = ActiveInlineSelection(
                itemID: itemID,
                payload: payload,
                trigger: trigger
            )
            var idsToReconfigure = [itemID]
            if let previousID, previousID != itemID {
                idsToReconfigure.append(previousID)
            }
            reconfigureItemsByID(idsToReconfigure)
        }

        private func endInlineSelection(for itemID: String) {
            guard activeInlineSelection?.itemID == itemID else { return }
            activeInlineSelection = nil
            reconfigureItemsByID([itemID])
        }

        private func reconfigureItemsByID(_ ids: [String]) {
            guard let collectionView, let dataSource else { return }
            var snapshot = dataSource.snapshot()
            let valid = ids.filter { snapshot.indexOfItem($0) != nil }
            guard !valid.isEmpty else { return }
            snapshot.reconfigureItems(valid)
            UIView.performWithoutAnimation {
                dataSource.apply(snapshot, animatingDifferences: false)
                let paths = valid.compactMap { dataSource.indexPath(for: $0) }
                if !paths.isEmpty {
                    for ip in paths {
                        collectionView.cellForItem(at: ip)?.contentView.invalidateIntrinsicContentSize()
                    }
                    let invalidation = UICollectionViewLayoutInvalidationContext()
                    invalidation.invalidateItems(at: paths)
                    collectionView.collectionViewLayout.invalidateLayout(with: invalidation)
                    collectionView.layoutIfNeeded()
                }
            }
        }

        // MARK: - UIEditMenuInteractionDelegate

        nonisolated func editMenuInteraction(
            _ interaction: UIEditMenuInteraction,
            targetRectFor configuration: UIEditMenuConfiguration
        ) -> CGRect {
            MainActor.assumeIsolated {
                CGRect(
                    x: configuration.sourcePoint.x - 1,
                    y: configuration.sourcePoint.y - 12,
                    width: 2,
                    height: 24
                )
            }
        }

        nonisolated func editMenuInteraction(
            _ interaction: UIEditMenuInteraction,
            menuFor configuration: UIEditMenuConfiguration,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            MainActor.assumeIsolated {
                guard let target = self.pendingMenuTarget else { return nil }
                let selectText = UIAction(
                    title: String(localized: "Select Text"),
                    image: UIImage(systemName: "selection.pin.in.out")
                ) { [weak self] _ in
                    guard let self else { return }
                    MobileHaptics.selection()
                    self.beginInlineSelection(
                        itemID: target.itemID,
                        payload: target.payload,
                        trigger: InPlaceSelectionTrigger(
                            point: target.cellPoint,
                            relativeY: target.relativeY
                        )
                    )
                }
                let copyAll = UIAction(
                    title: String(localized: "Copy All"),
                    image: UIImage(systemName: "doc.on.doc")
                ) { _ in
                    UIPasteboard.general.string = target.payload.copyText
                    MobileHaptics.success()
                    target.payload.onCopied?()
                }
                return UIMenu(children: [selectText, copyAll])
            }
        }

        // MARK: - Measured Height Cache Tracking

        func collectionView(
            _ collectionView: UICollectionView,
            willDisplay cell: UICollectionViewCell,
            forItemAt indexPath: IndexPath
        ) {
            recordMeasuredHeight(cell.bounds.height, for: indexPath)
        }

        func collectionView(
            _ collectionView: UICollectionView,
            didEndDisplaying cell: UICollectionViewCell,
            forItemAt indexPath: IndexPath
        ) {
            recordMeasuredHeight(cell.bounds.height, for: indexPath)
        }

        private func recordMeasuredHeight(_ height: CGFloat, for indexPath: IndexPath) {
            guard indexPath.section == 1,
                  height > 1,
                  let itemID = dataSource?.itemIdentifier(for: indexPath) else {
                return
            }
            if let old = measuredHeightsByID[itemID] {
                guard abs(old - height) > 0.5 else { return }
                measuredHeightSum += (height - old)
                measuredHeightsByID[itemID] = height
            } else {
                measuredHeightsByID[itemID] = height
                measuredHeightSum += height
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Do not fire tap-to-dismiss-keyboard simultaneously with a long-press
            // menu gesture (whose finger-up would otherwise trigger a tap and dismiss
            // the freshly presented edit menu).
            if gestureRecognizer === backgroundTapRecognizer && otherGestureRecognizer is UILongPressGestureRecognizer {
                return false
            }
            if gestureRecognizer === longPressRecognizer && otherGestureRecognizer is UITapGestureRecognizer {
                return false
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldReceive touch: UITouch
        ) -> Bool {
            if gestureRecognizer === longPressRecognizer {
                guard let collectionView,
                      activeInlineSelection == nil,
                      !collectionView.isDragging,
                      !collectionView.isDecelerating,
                      let payloadProvider = parent.contextMenuPayload else {
                    return false
                }
                let point = touch.location(in: collectionView)
                guard let indexPath = collectionView.indexPathForItem(at: point),
                      indexPath.section == 1,
                      let itemID = dataSource?.itemIdentifier(for: indexPath),
                      let item = itemsByID[itemID],
                      let payload = payloadProvider(item),
                      payload.copyText.hasNonWhitespaceContent else {
                    return false
                }
                return true
            }
            var current = touch.view
            while let view = current, view !== collectionView {
                if view is UIControl || view is UITextView {
                    return false
                }
                current = view.superview
            }
            return true
        }

        // MARK: - UIScrollViewDelegate (Zero-SwiftUI-State 120Hz Path)

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            isAnimatedProgrammaticScroll = false
            animatedScrollGeneration &+= 1
            isUserScrolling = true
            hasPerformedInitialBottomScroll = true
            initialPinDeadline = nil
            activePrependAnchor = nil
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                finishUserScroll(scrollView)
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            finishUserScroll(scrollView)
        }

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            finishAnimatedProgrammaticScroll(scrollView)
        }

        func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
            isAnimatedProgrammaticScroll = false
            animatedScrollGeneration &+= 1
            isUserScrolling = false
            hasPerformedInitialBottomScroll = true
            initialPinDeadline = nil
            isPinnedToBottom = isNearBottom(scrollView)
            publishJumpButtonIfNeeded()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !isProgrammaticScroll && !isAnimatedProgrammaticScroll else { return }
            if isUserScrolling {
                isPinnedToBottom = isNearBottom(scrollView)
                publishJumpButtonIfNeeded()
                maybeTriggerAutoLoadEarlier(scrollView)
            }
        }

        private func finishAnimatedProgrammaticScroll(_ scrollView: UIScrollView) {
            isAnimatedProgrammaticScroll = false
            animatedScrollGeneration &+= 1
            if isPinnedToBottom && !isUserScrolling {
                // Keep auto-pinning armed briefly while newly revealed bottom cells
                // finish self-sizing after an explicit jump-to-bottom animation.
                allowAutoPinUntil = Date().addingTimeInterval(0.45)
                pinToBottomOffsetImmediately()
            }
            publishJumpButtonIfNeeded()
        }

        private func finishUserScroll(_ scrollView: UIScrollView) {
            isUserScrolling = false
            isPinnedToBottom = isNearBottom(scrollView)
            publishJumpButtonIfNeeded()
            maybeTriggerAutoLoadEarlier(scrollView)
        }

        // MARK: - Anchor, Bottom Pinning & Auto-Load Earlier

        private func captureTopVisibleEntryAnchor(in collectionView: UICollectionView) -> (id: String, viewportOffset: CGFloat)? {
            let rawTopY = collectionView.contentOffset.y
            let effectiveTopY = max(0, rawTopY)
            let section1Visible = collectionView.indexPathsForVisibleItems
                .filter { $0.section == 1 }
                .sorted()
            for indexPath in section1Visible {
                guard let attr = collectionView.layoutAttributesForItem(at: indexPath),
                      attr.frame.maxY > effectiveTopY + 2,
                      let itemID = dataSource?.itemIdentifier(for: indexPath) else {
                    continue
                }
                let viewportOffset = VirtualizedTranscriptDiff.normalizedAnchorViewportOffset(
                    anchorMinY: attr.frame.minY,
                    contentOffsetY: rawTopY
                )
                return (itemID, viewportOffset)
            }
            if let first = section1Visible.first,
               let attr = collectionView.layoutAttributesForItem(at: first),
               let itemID = dataSource?.itemIdentifier(for: first) {
                let viewportOffset = VirtualizedTranscriptDiff.normalizedAnchorViewportOffset(
                    anchorMinY: attr.frame.minY,
                    contentOffsetY: rawTopY
                )
                return (itemID, viewportOffset)
            }
            if let firstID = orderedIDs.first {
                return (firstID, parent.contentPadding.top + 44)
            }
            return nil
        }

        private func restorePrependAnchor(
            id: String,
            indexPath: IndexPath,
            viewportOffset: CGFloat,
            in collectionView: UICollectionView
        ) {
            isProgrammaticScroll = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer {
                CATransaction.commit()
                isProgrammaticScroll = false
            }
            collectionView.layoutIfNeeded()
            collectionView.scrollToItem(at: indexPath, at: .top, animated: false)
            collectionView.layoutIfNeeded()
            // Re-run layout and re-apply offset up to 3 passes so newly revealed
            // self-sizing cells directly above the anchor settle before committing
            // the frame, preventing sudden downward jumps.
            for _ in 0..<3 {
                guard let attr = collectionView.layoutAttributesForItem(at: indexPath) else { break }
                let maxY = maxBottomOffsetY(collectionView)
                let targetY = VirtualizedTranscriptDiff.clampedPrependOffset(
                    anchorMinY: attr.frame.minY,
                    viewportOffset: viewportOffset,
                    maxOffsetY: maxY
                )
                let moved = abs(collectionView.contentOffset.y - targetY) > 0.5
                if moved {
                    collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
                }
                collectionView.layoutIfNeeded()
                if !moved { break }
            }
            activePrependAnchor = (
                id: id,
                viewportOffset: viewportOffset,
                deadline: Date().addingTimeInterval(0.30)
            )
        }

        @discardableResult
        private func maintainActivePrependAnchorIfNeeded(in collectionView: UICollectionView) -> Bool {
            guard let anchor = activePrependAnchor else { return false }
            guard !isUserScrolling, Date() < anchor.deadline else {
                activePrependAnchor = nil
                return false
            }
            guard let indexPath = dataSource?.indexPath(for: anchor.id),
                  let attr = collectionView.layoutAttributesForItem(at: indexPath) else {
                activePrependAnchor = nil
                return false
            }
            let maxY = maxBottomOffsetY(collectionView)
            let targetY = VirtualizedTranscriptDiff.clampedPrependOffset(
                anchorMinY: attr.frame.minY,
                viewportOffset: anchor.viewportOffset,
                maxOffsetY: maxY
            )
            guard abs(collectionView.contentOffset.y - targetY) > 1.0 else {
                return true
            }
            isProgrammaticScroll = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
            CATransaction.commit()
            isProgrammaticScroll = false
            return true
        }

        private func scrollToBottom(animated: Bool) {
            guard let collectionView else { return }
            isProgrammaticScroll = true
            defer { isProgrammaticScroll = false }

            if !animated {
                isAnimatedProgrammaticScroll = false
                animatedScrollGeneration &+= 1
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                collectionView.layoutIfNeeded()
                let lastSection = collectionView.numberOfSections - 1
                if lastSection >= 0 {
                    let count = collectionView.numberOfItems(inSection: lastSection)
                    if count > 0 {
                        let lastIP = IndexPath(item: count - 1, section: lastSection)
                        collectionView.scrollToItem(at: lastIP, at: .bottom, animated: false)
                        collectionView.layoutIfNeeded()
                    }
                }
                let maxY = maxBottomOffsetY(collectionView)
                if maxY > 0 {
                    collectionView.setContentOffset(CGPoint(x: 0, y: maxY), animated: false)
                }
                CATransaction.commit()
            } else {
                let maxY = maxBottomOffsetY(collectionView)
                guard abs(collectionView.contentOffset.y - maxY) > 1.0 else {
                    isAnimatedProgrammaticScroll = false
                    animatedScrollGeneration &+= 1
                    return
                }
                isAnimatedProgrammaticScroll = true
                animatedScrollGeneration &+= 1
                let expectedGeneration = animatedScrollGeneration
                collectionView.setContentOffset(CGPoint(x: 0, y: maxY), animated: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self, weak collectionView] in
                    guard let self,
                          let collectionView,
                          self.isAnimatedProgrammaticScroll,
                          self.animatedScrollGeneration == expectedGeneration else { return }
                    self.finishAnimatedProgrammaticScroll(collectionView)
                }
            }
        }

        private func pinToBottomOffsetImmediately() {
            guard let collectionView else { return }
            isProgrammaticScroll = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer {
                CATransaction.commit()
                isProgrammaticScroll = false
            }
            collectionView.layoutIfNeeded()
            for _ in 0..<2 {
                let maxY = maxBottomOffsetY(collectionView)
                guard maxY > 0, abs(collectionView.contentOffset.y - maxY) > 1.0 else { break }
                collectionView.setContentOffset(CGPoint(x: 0, y: maxY), animated: false)
                collectionView.layoutIfNeeded()
            }
        }

        private func maxBottomOffsetY(_ scrollView: UIScrollView) -> CGFloat {
            let insets = scrollView.adjustedContentInset
            return max(-insets.top, scrollView.contentSize.height - scrollView.bounds.height + insets.bottom)
        }

        private func isNearBottom(
            _ scrollView: UIScrollView,
            threshold: CGFloat = VirtualizedTranscriptDiff.defaultBottomPinThreshold
        ) -> Bool {
            VirtualizedTranscriptDiff.isNearBottom(
                contentHeight: scrollView.contentSize.height,
                visibleHeight: scrollView.bounds.height,
                contentOffsetY: scrollView.contentOffset.y,
                bottomInset: scrollView.adjustedContentInset.bottom,
                threshold: threshold
            )
        }

        private func publishJumpButtonIfNeeded(deferred: Bool = false) {
            if deferred {
                guard !pendingJumpButtonPublish else { return }
                pendingJumpButtonPublish = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.pendingJumpButtonPublish = false
                    self.publishJumpButtonIfNeeded(deferred: false)
                }
                return
            }
            guard let collectionView else { return }
            let hasOverflow = collectionView.contentSize.height > collectionView.bounds.height + 24
            let shouldShow = hasOverflow && !isPinnedToBottom
            if shouldShow != lastPublishedShowJumpButton || shouldShow != parent.showJumpButton {
                lastPublishedShowJumpButton = shouldShow
                parent.onShowJumpButtonChanged(shouldShow)
            }
        }

        private func maybeTriggerAutoLoadEarlier(_ scrollView: UIScrollView) {
            guard let onLoadEarlier = parent.onLoadEarlier,
                  parent.hasEarlierContent,
                  !parent.isLoadingEarlier,
                  !awaitingPrependAnchor,
                  Date() >= suppressAutoLoadUntil else {
                return
            }
            let contentH = scrollView.contentSize.height
            let visibleH = scrollView.bounds.height
            let offsetY = scrollView.contentOffset.y

            let shouldTrigger = VirtualizedTranscriptDiff.shouldAutoLoadEarlier(
                contentHeight: contentH,
                visibleHeight: visibleH,
                offsetY: offsetY,
                isPinnedToBottom: isPinnedToBottom,
                isUserScrolling: isUserScrolling
            )
            guard shouldTrigger else { return }

            awaitingPrependAnchor = true
            isPinnedToBottom = false
            onLoadEarlier()
        }
    }
}
