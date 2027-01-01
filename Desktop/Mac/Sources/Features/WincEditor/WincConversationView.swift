import AppKit
import CoreVideo
import IOSurface
import QuartzCore
import SwiftUI

/// Payload for rendering the live task checklist inline inside
/// `WincConversationView`'s scrollable document so it follows the conversation
/// instead of docking/pinning above the composer.
struct WincConversationInlineChecklist: Equatable {
    let sessionIdentity: String
    let checklist: AgentSessionChecklist
    let isSessionRunning: Bool
    let isVisible: Bool
    let palette: CodexThreadPalette

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sessionIdentity == rhs.sessionIdentity
            && lhs.checklist == rhs.checklist
            && lhs.isSessionRunning == rhs.isSessionRunning
            && lhs.isVisible == rhs.isVisible
            && lhs.palette.isDark == rhs.palette.isDark
            && lhs.palette.canvasBgRGB == rhs.palette.canvasBgRGB
    }
}

/// Pure vertical placement math for the inline checklist card hosted inside
/// `WincConversationContainerNSView.documentView`.
enum WincConversationInlineChecklistLayout {
    static let topGapAfterLastBlock: CGFloat = 12
    static let bottomPadding: CGFloat = 24

    static func metrics(
        wincContentHeight: CGFloat,
        documentPadBottom: CGFloat,
        viewportHeight: CGFloat,
        cardHeight: CGFloat
    ) -> (cardOriginY: CGFloat, totalContentHeight: CGFloat) {
        guard cardHeight > 0.5 else {
            return (0, max(wincContentHeight, viewportHeight, 1))
        }
        let contentBottomBeforePad = max(0, wincContentHeight - max(0, documentPadBottom))
        let cardOriginY = contentBottomBeforePad + topGapAfterLastBlock
        let totalHeight = max(
            cardOriginY + cardHeight + bottomPadding,
            wincContentHeight,
            viewportHeight,
            1
        )
        return (cardOriginY, totalHeight)
    }
}

/// Native single-surface Winc conversation renderer backed by a single viewport-sized
/// double-buffered `IOSurface` canvas overlaid with a transparent `NSScrollView` for
/// authentic 120Hz macOS momentum scrolling, elastic rubber-banding, and overlay scrollbars.
///
/// Replaces multi-view SwiftUI `VStack` + per-block `WincInlineMarkdownView` stacks with
/// O(1) GPU memory, O(log N + visible) frame rendering, continuous cross-block text
/// selection, and unified search.
struct WincConversationView: NSViewRepresentable {
    let document: WincConversationDocument
    let documentRevision: Int
    let isDark: Bool
    var fontSize: Float = 13.5
    var searchQuery: String = ""
    var searchOptions: AgentSessionSearchOptions = AgentSessionSearchOptions()
    var activeSearchMatchIndex: Int? = nil
    var searchScrollToken: Int = 0
    var scrollToBottomToken: Int = 0
    var scrollToTurnID: String? = nil
    var scrollToTurnToken: Int = 0
    var initialScrollToBottom: Bool = true
    var isPinnedToBottom: Bool = false
    var preserveAnchorOnPrepend: Bool = false
    var inlineChecklist: WincConversationInlineChecklist? = nil
    var onScrollMetricsChange: ((WincConversationScrollMetrics) -> Void)? = nil
    var onActiveTurnIndexChange: ((Int?) -> Void)? = nil
    var onSearchStateChange: ((Int, Bool) -> Void)? = nil
    var onAction: ((WincConversationAction) -> Void)? = nil
    var contextMenuBuilder: ((WincConversationContextTarget, String?, @escaping () -> Void) -> NSMenu)? = nil

    func makeNSView(context: Context) -> WincConversationContainerNSView {
        let view = WincConversationContainerNSView(fontSize: fontSize)
        applyConfiguration(to: view)
        return view
    }

    func updateNSView(_ nsView: WincConversationContainerNSView, context: Context) {
        applyConfiguration(to: nsView)
    }

    static func dismantleNSView(_ nsView: WincConversationContainerNSView, coordinator: ()) {
        nsView.teardown()
    }

    private func applyConfiguration(to view: WincConversationContainerNSView) {
        view.configure(
            document: document,
            documentRevision: documentRevision,
            isDark: isDark,
            searchQuery: searchQuery,
            searchOptions: searchOptions,
            activeSearchMatchIndex: activeSearchMatchIndex,
            searchScrollToken: searchScrollToken,
            scrollToBottomToken: scrollToBottomToken,
            scrollToTurnID: scrollToTurnID,
            scrollToTurnToken: scrollToTurnToken,
            initialScrollToBottom: initialScrollToBottom,
            isPinnedToBottom: isPinnedToBottom,
            preserveAnchorOnPrepend: preserveAnchorOnPrepend,
            inlineChecklist: inlineChecklist,
            onScrollMetricsChange: onScrollMetricsChange,
            onActiveTurnIndexChange: onActiveTurnIndexChange,
            onSearchStateChange: onSearchStateChange,
            onAction: onAction,
            contextMenuBuilder: contextMenuBuilder
        )
    }
}

// MARK: - Container View (Viewport Canvas + Transparent Native NSScrollView)

@MainActor
final class WincConversationContainerNSView: NSView, WincReclaimableRenderView {
    let controller: WincEditorController
    private let canvasView: WincConversationCanvasNSView
    private let scrollView: WincConversationScrollView
    private let documentView: WincConversationDocumentNSView

    private var loadedRevision: Int = -1
    private var loadedIsDark: Bool?
    private var loadedBgRGB: UInt32?
    private var loadedSearchQuery: String = ""
    private var loadedSearchOptions = AgentSessionSearchOptions()
    private var loadedActiveSearchMatchIndex: Int?
    private var lastSearchScrollToken: Int = 0
    private var lastScrollToBottomToken: Int = 0
    private var lastScrollToTurnToken: Int = 0
    private var hasPerformedInitialScroll = false
    private var initialScrollToBottom = true
    private var isPinnedToBottom = false
    private var measuredContentHeight: CGFloat = 1
    private var wincMeasuredHeight: CGFloat = 1
    private var loadedDocumentPadBottom: CGFloat = 36
    private var lastMeasuredWidth: CGFloat = 0
    private var isConversationLoaded = false
    private var pendingScrollToMatchIndex: Int?
    private var pendingScrollToTurnID: String?

    /// Lazily mounted SwiftUI hosting controller whose view sits inside
    /// `documentView` so the live task checklist scrolls naturally with the
    /// conversation instead of pinning above the composer.
    private var checklistHostingController: NSHostingController<AnyView>?
    private var loadedInlineChecklist: WincConversationInlineChecklist?

    private var onScrollMetricsChange: ((WincConversationScrollMetrics) -> Void)?
    private var onActiveTurnIndexChange: ((Int?) -> Void)?
    private var onSearchStateChange: ((Int, Bool) -> Void)?
    private var onAction: ((WincConversationAction) -> Void)?
    private var contextMenuBuilder: ((WincConversationContextTarget, String?, @escaping () -> Void) -> NSMenu)?

    private var lastReportedSearchKey: String?
    private var lastReportedSearchCount: Int = -1
    private var lastReportedSearchError = false
    private var lastReportedMetrics: WincConversationScrollMetrics?
    private var lastReportedActiveTurnIndex: Int? = Int.min

    private var spinnerTimer: Timer?
    private var spinnerPhase: Float = 0

    /// Flipped NSView subview on `documentView` that renders the warm amber
    /// gradient + golden border pulse directly over the anchored turn's user
    /// prompt bubble in exact top-down document coordinates.
    private let promptFlashView = WincPromptFlashOverlayNSView(frame: .zero)
    private var anchoredTurnID: String?
    private var anchoredTurnExpiresAt: CFTimeInterval = 0
    private var pendingFlashTurnID: String?
    private var deferredFlashWork: DispatchWorkItem?
    private var hasPresentedFirstFrame = false
    private var isProgrammaticScroll = false
    private var programmaticScrollUntil: CFTimeInterval = 0

    init(fontSize: Float) {
        self.controller = WincEditorController(
            fontSize: fontSize,
            initialSize: CGSize(width: 1, height: 1)
        )
        self.canvasView = WincConversationCanvasNSView(controller: controller)
        self.scrollView = WincConversationScrollView()
        self.documentView = WincConversationDocumentNSView()
        super.init(frame: .zero)

        wantsLayer = true
        layer?.masksToBounds = true

        canvasView.autoresizingMask = [.width, .height]
        addSubview(canvasView)

        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.verticalScrollElasticity = .automatic
        scrollView.horizontalScrollElasticity = .none
        scrollView.borderType = .noBorder
        scrollView.autoresizingMask = [.width, .height]
        scrollView.documentView = documentView
        scrollView.horizontalScrollHandler = { [weak self] dx, event in
            self?.handleHorizontalScroll(dx: dx, event: event) ?? false
        }
        addSubview(scrollView)

        documentView.owner = self
        promptFlashView.isHidden = true
        documentView.addSubview(promptFlashView)

        let clipView = scrollView.contentView
        clipView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleClipBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: clipView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        spinnerTimer?.invalidate()
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    func teardown() {
        stopSpinnerTimer()
        cancelPromptFlash()
        pendingScrollToTurnID = nil
        pendingFlashTurnID = nil
        hasPresentedFirstFrame = false
        NotificationCenter.default.removeObserver(self)
        onScrollMetricsChange = nil
        onActiveTurnIndexChange = nil
        onSearchStateChange = nil
        onAction = nil
        contextMenuBuilder = nil
        checklistHostingController?.view.removeFromSuperview()
        checklistHostingController = nil
        loadedInlineChecklist = nil
        canvasView.releaseSurfaces()
        controller.resize(width: 1, height: 1, scale: 1)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopSpinnerTimer()
            deferredFlashWork?.cancel()
            deferredFlashWork = nil
            promptFlashView.cancel()
            hasPresentedFirstFrame = false
            canvasView.releaseSurfaces()
            controller.resize(width: 1, height: 1, scale: 1)
        } else if !isHiddenOrHasHiddenAncestor {
            syncViewportSizeAndRender(immediate: false)
            updateSpinnerTimerIfNeeded()
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        _ = reclaimOffscreenRenderBuffers()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        restoreRenderBuffersIfNeeded()
    }

    @discardableResult
    func reclaimOffscreenRenderBuffers() -> Bool {
        stopSpinnerTimer()
        deferredFlashWork?.cancel()
        deferredFlashWork = nil
        let hadBuffers = canvasView.hasAllocatedSurfaces
        // Reclaim both GPU IOSurface ping-pong buffers and the Rust CPU
        // pixel framebuffer while hidden or occluded in an inactive tab;
        // the Rust Winc document, shared glyphs, measured layout, and
        // NSScrollView scroll offset remain intact for synchronous re-render.
        canvasView.releaseSurfaces()
        controller.resize(width: 1, height: 1, scale: 1)
        return hadBuffers
    }

    func restoreRenderBuffersIfNeeded() {
        guard window != nil, !isHiddenOrHasHiddenAncestor else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        guard !canvasView.hasMatchingSurfaces(forBounds: bounds.size, scale: scale) else { return }
        syncViewportSizeAndRender(immediate: true)
        updateSpinnerTimerIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncViewportSizeAndRender(immediate: false)
    }

    override func layout() {
        canvasView.frame = bounds
        scrollView.frame = bounds
        super.layout()
        syncViewportSizeAndRender(immediate: false)
    }

    // MARK: - Configuration & Incremental Updates

    func configure(
        document: WincConversationDocument,
        documentRevision: Int,
        isDark: Bool,
        searchQuery: String,
        searchOptions: AgentSessionSearchOptions,
        activeSearchMatchIndex: Int?,
        searchScrollToken: Int,
        scrollToBottomToken: Int,
        scrollToTurnID: String?,
        scrollToTurnToken: Int,
        initialScrollToBottom: Bool,
        isPinnedToBottom: Bool,
        preserveAnchorOnPrepend: Bool,
        inlineChecklist: WincConversationInlineChecklist? = nil,
        onScrollMetricsChange: ((WincConversationScrollMetrics) -> Void)?,
        onActiveTurnIndexChange: ((Int?) -> Void)?,
        onSearchStateChange: ((Int, Bool) -> Void)?,
        onAction: ((WincConversationAction) -> Void)?,
        contextMenuBuilder: ((WincConversationContextTarget, String?, @escaping () -> Void) -> NSMenu)?
    ) {
        self.onScrollMetricsChange = onScrollMetricsChange
        self.onActiveTurnIndexChange = onActiveTurnIndexChange
        self.onSearchStateChange = onSearchStateChange
        self.onAction = onAction
        self.contextMenuBuilder = contextMenuBuilder
        self.initialScrollToBottom = initialScrollToBottom
        self.isPinnedToBottom = isPinnedToBottom

        let themeChanged = loadedIsDark != isDark
        let bgChanged = loadedBgRGB != document.customBgRGB
        let docChanged = loadedRevision != documentRevision
        let checklistChanged = loadedInlineChecklist != inlineChecklist
        let searchChanged = loadedSearchQuery != searchQuery || loadedSearchOptions != searchOptions
        let activeChanged = loadedActiveSearchMatchIndex != activeSearchMatchIndex
        let searchTokenChanged = lastSearchScrollToken != searchScrollToken
        let scrollBottomRequested = lastScrollToBottomToken != scrollToBottomToken
        let scrollTurnRequested = lastScrollToTurnToken != scrollToTurnToken && scrollToTurnID != nil

        let previousContentHeight = measuredContentHeight
        let clipView = scrollView.contentView
        let previousScrollY = clipView.bounds.origin.y
        let viewportH = max(clipView.bounds.height, bounds.height)
        let wasNearBottom = previousContentHeight <= viewportH + 12
            || (previousContentHeight - (previousScrollY + viewportH)) <= 48

        if themeChanged {
            loadedIsDark = isDark
            if let handle = controller.handle {
                winc_embed_set_theme(handle, isDark)
            }
            scrollView.scrollerKnobStyle = isDark ? .light : .dark
        }

        if themeChanged || bgChanged {
            loadedBgRGB = document.customBgRGB
            updateBackgroundColor(isDark: isDark, customRGB: document.customBgRGB)
        }

        if docChanged {
            loadedRevision = documentRevision
            loadedDocumentPadBottom = CGFloat(document.padBottom)
            let wire = document.encodeWireData()
            if isConversationLoaded {
                _ = controller.updateConversation(wireData: wire)
            } else {
                isConversationLoaded = controller.openConversation(wireData: wire)
            }
            lastReportedSearchKey = nil
        }

        if checklistChanged {
            updateInlineChecklistView(inlineChecklist)
        }

        if searchChanged || (docChanged && !searchQuery.isEmpty) {
            loadedSearchQuery = searchQuery
            loadedSearchOptions = searchOptions
            if let handle = controller.handle {
                searchQuery.withCString { cQuery in
                    winc_embed_set_search(
                        handle,
                        cQuery,
                        searchOptions.matchCase,
                        searchOptions.matchWholeWord,
                        searchOptions.useRegularExpression
                    )
                }
            }
            lastReportedSearchKey = nil
        }

        if activeChanged {
            loadedActiveSearchMatchIndex = activeSearchMatchIndex
            controller.setMarkdownActiveSearchMatch(activeSearchMatchIndex)
        }

        lastSearchScrollToken = searchScrollToken
        lastScrollToBottomToken = scrollToBottomToken
        lastScrollToTurnToken = scrollToTurnToken

        let width = max(bounds.width, 160)
        if docChanged || themeChanged || checklistChanged || abs(lastMeasuredWidth - width) > 0.5 {
            remeasureDocumentHeight(width: width)
        }

        let hasActiveTurnAnchor = !scrollTurnRequested
            && pendingScrollToTurnID == nil
            && activeAnchoredTurnID() != nil

        if (docChanged || checklistChanged) && hasPerformedInitialScroll && !scrollTurnRequested {
            if let anchorID = activeAnchoredTurnID() {
                // Keep the recently anchored turn locked in place and refresh
                // its flash overlay rect if images or linkified markdown shift
                // document height right after opening.
                _ = scrollToTurn(id: anchorID, animated: false, restartFlash: false)
            } else {
                let deltaH = measuredContentHeight - previousContentHeight
                if preserveAnchorOnPrepend && docChanged && deltaH > 1 {
                    // Keep reading position stable when earlier turns are prepended at top.
                    setScrollOriginY(previousScrollY + deltaH, animated: false)
                } else if (isPinnedToBottom || wasNearBottom) && searchQuery.isEmpty && deltaH > 0.5 {
                    // Follow live streaming output smoothly without fighting manual scroll-up.
                    scrollToBottom(animated: false)
                }
            }
        }

        if !hasPerformedInitialScroll && isConversationLoaded && bounds.height > 1 {
            hasPerformedInitialScroll = true
            if initialScrollToBottom && searchQuery.isEmpty && !scrollTurnRequested && pendingScrollToTurnID == nil && !hasActiveTurnAnchor {
                scrollToBottom(animated: false)
            }
        }

        if scrollTurnRequested, let targetTurnID = scrollToTurnID {
            pendingScrollToTurnID = targetTurnID
            if window != nil && bounds.width >= 1 && bounds.height >= 1 {
                if scrollToTurn(id: targetTurnID, animated: hasPresentedFirstFrame, restartFlash: true) {
                    pendingScrollToTurnID = nil
                }
            }
        } else if let pendingTurnID = pendingScrollToTurnID, docChanged, window != nil, bounds.width >= 1 && bounds.height >= 1 {
            if scrollToTurn(id: pendingTurnID, animated: false, restartFlash: true) {
                pendingScrollToTurnID = nil
            }
        }

        if scrollBottomRequested {
            pendingScrollToTurnID = nil
            clearTurnAnchor()
            scrollToBottom(animated: true)
        }

        if searchQuery.isEmpty {
            pendingScrollToMatchIndex = nil
            reportSearchStateIfNeeded(query: "", options: searchOptions, count: 0, hasError: false)
        } else {
            let count = controller.conversationSearchMatchCount()
            let hasError = controller.handle.map { winc_embed_status($0).search_has_error } ?? false
            reportSearchStateIfNeeded(
                query: searchQuery,
                options: searchOptions,
                count: count,
                hasError: hasError
            )
            if let active = activeSearchMatchIndex,
               active >= 0,
               active < count,
               (activeChanged || searchTokenChanged) {
                pendingScrollToMatchIndex = active
                scrollToSearchMatch(at: active, animated: true)
            }
        }

        let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let needsSurfaceRestore = window != nil
            && !isHiddenOrHasHiddenAncestor
            && bounds.width >= 1
            && bounds.height >= 1
            && !canvasView.hasMatchingSurfaces(forBounds: bounds.size, scale: backingScale)
        if docChanged || themeChanged || bgChanged || searchChanged || activeChanged || needsSurfaceRestore {
            syncViewportSizeAndRender(immediate: false)
        }
        updateSpinnerTimerIfNeeded()
    }

    private func updateBackgroundColor(isDark: Bool, customRGB: UInt32?) {
        let rgb = customRGB ?? AdeckTerminalTheme.resolvedBackgroundRGB(isDark: isDark)
        let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
        let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
        let b = CGFloat(rgb & 0xFF) / 255.0
        let color = NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0).cgColor
        layer?.backgroundColor = color
        canvasView.layer?.backgroundColor = color
    }

    private func makeInlineChecklistRootView(_ model: WincConversationInlineChecklist) -> AnyView {
        AnyView(
            AgentSessionChecklistBar(
                sessionIdentity: model.sessionIdentity,
                checklist: model.checklist,
                isSessionRunning: model.isSessionRunning,
                isVisible: model.isVisible,
                isInlineInConversation: true,
                onLayoutHeightChanged: { [weak self] in
                    self?.handleInlineChecklistHeightChanged()
                },
                palette: model.palette
            )
            .environment(\.colorScheme, model.palette.isDark ? .dark : .light)
        )
    }

    private func updateInlineChecklistView(_ model: WincConversationInlineChecklist?) {
        loadedInlineChecklist = model
        guard let model else {
            checklistHostingController?.view.removeFromSuperview()
            checklistHostingController = nil
            return
        }
        let rootView = makeInlineChecklistRootView(model)
        if let existing = checklistHostingController {
            existing.rootView = rootView
        } else {
            let hosting = NSHostingController(rootView: rootView)
            hosting.sizingOptions = []
            hosting.view.translatesAutoresizingMaskIntoConstraints = true
            hosting.view.wantsLayer = true
            hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
            documentView.addSubview(hosting.view)
            checklistHostingController = hosting
        }
    }

    private func handleInlineChecklistHeightChanged() {
        guard isConversationLoaded, checklistHostingController != nil else { return }
        let clipView = scrollView.contentView
        let viewportH = max(clipView.bounds.height, bounds.height)
        let previousHeight = measuredContentHeight
        let previousScrollY = clipView.bounds.origin.y
        let wasNearBottom = previousHeight <= viewportH + 12
            || (previousHeight - (previousScrollY + viewportH)) <= 48

        layoutDocumentAndInlineChecklist(width: max(bounds.width, 160))

        let deltaH = measuredContentHeight - previousHeight
        guard abs(deltaH) > 0.5 else { return }
        if (isPinnedToBottom || wasNearBottom) && loadedSearchQuery.isEmpty && deltaH > 0 {
            scrollToBottom(animated: false)
        } else {
            let maxY = max(0, measuredContentHeight - viewportH)
            let clampedY = min(max(previousScrollY, 0), maxY)
            if abs(clampedY - previousScrollY) > 0.5 {
                setScrollOriginY(clampedY, animated: false)
            }
        }
    }

    private func remeasureDocumentHeight(width: CGFloat) {
        guard isConversationLoaded else { return }
        let safeW = max(width, 160)
        wincMeasuredHeight = controller.conversationMeasureHeight(forWidth: safeW)
        lastMeasuredWidth = safeW
        layoutDocumentAndInlineChecklist(width: safeW)
    }

    private func layoutDocumentAndInlineChecklist(width: CGFloat) {
        let safeW = max(width, 160)
        let containerWidth = max(bounds.width, 1)
        let cardHeight: CGFloat
        if let hosting = checklistHostingController {
            let measured = hosting.sizeThatFits(in: CGSize(width: safeW, height: .greatestFiniteMagnitude))
            cardHeight = ceil(max(0, measured.height))
        } else {
            cardHeight = 0
        }

        let placement = WincConversationInlineChecklistLayout.metrics(
            wincContentHeight: wincMeasuredHeight,
            documentPadBottom: loadedDocumentPadBottom,
            viewportHeight: bounds.height,
            cardHeight: cardHeight
        )
        measuredContentHeight = placement.totalContentHeight

        let targetSize = NSSize(width: containerWidth, height: measuredContentHeight)
        if abs(documentView.frame.width - targetSize.width) > 0.5
            || abs(documentView.frame.height - targetSize.height) > 0.5 {
            documentView.setFrameSize(targetSize)
        }

        if let hosting = checklistHostingController {
            let cardFrame = CGRect(x: 0, y: placement.cardOriginY, width: containerWidth, height: cardHeight)
            if abs(hosting.view.frame.origin.y - cardFrame.origin.y) > 0.5
                || abs(hosting.view.frame.width - cardFrame.width) > 0.5
                || abs(hosting.view.frame.height - cardFrame.height) > 0.5 {
                hosting.view.frame = cardFrame
            }
        }
        reportScrollMetricsIfChanged()
    }

    private func syncViewportSizeAndRender(immediate: Bool) {
        guard window != nil, isConversationLoaded, !isHiddenOrHasHiddenAncestor else { return }
        let w = bounds.width
        let h = bounds.height
        guard w >= 1, h >= 1 else { return }

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        if abs(lastMeasuredWidth - w) > 0.5 {
            let oldMax = max(1, measuredContentHeight - h)
            let oldRatio = scrollView.contentView.bounds.origin.y / oldMax
            let wasAtBottom = oldMax <= 2 || oldRatio >= 0.995
            remeasureDocumentHeight(width: w)
            if let anchorID = activeAnchoredTurnID() {
                _ = scrollToTurn(id: anchorID, animated: false, restartFlash: false)
            } else if wasAtBottom && hasPerformedInitialScroll && loadedSearchQuery.isEmpty && pendingScrollToTurnID == nil {
                scrollToBottom(animated: false)
            }
        } else if measuredContentHeight < h {
            measuredContentHeight = h
            documentView.setFrameSize(NSSize(width: w, height: h))
        }

        if !hasPerformedInitialScroll {
            hasPerformedInitialScroll = true
            if initialScrollToBottom && loadedSearchQuery.isEmpty && pendingScrollToTurnID == nil && activeAnchoredTurnID() == nil {
                scrollToBottom(animated: false)
            }
        }

        if let pendingIdx = pendingScrollToMatchIndex {
            pendingScrollToMatchIndex = nil
            scrollToSearchMatch(at: pendingIdx, animated: false)
        }
        if let pendingTurnID = pendingScrollToTurnID {
            if scrollToTurn(id: pendingTurnID, animated: false, restartFlash: true) {
                pendingScrollToTurnID = nil
            }
        }

        controller.resize(width: w, height: h, scale: scale)
        controller.conversationSetScrollY(scrollView.contentView.bounds.origin.y)
        canvasView.render(scale: scale, immediate: immediate)
        hasPresentedFirstFrame = true
        if pendingFlashTurnID != nil {
            scheduleDeferredPromptFlash()
        }
        reportScrollMetricsIfChanged()
    }

    // MARK: - Scrolling & Search Reveal

    @objc private func handleClipBoundsDidChange(_ notification: Notification) {
        guard window != nil, isConversationLoaded else { return }
        if !isProgrammaticScroll && CACurrentMediaTime() >= programmaticScrollUntil && anchoredTurnID != nil {
            // User started manually scrolling; release the temporary post-jump
            // anchor lock so manual scrolling is never fought.
            anchoredTurnID = nil
            anchoredTurnExpiresAt = 0
        }
        controller.conversationSetScrollY(scrollView.contentView.bounds.origin.y)
        if !isHiddenOrHasHiddenAncestor, bounds.width >= 1, bounds.height >= 1 {
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            if !canvasView.hasMatchingSurfaces(forBounds: bounds.size, scale: scale) {
                syncViewportSizeAndRender(immediate: true)
                return
            }
            // Render synchronously inside the scroll notification for zero-lag 120Hz tracking!
            canvasView.render(scale: scale, immediate: true)
        }
        reportScrollMetricsIfChanged()
    }

    private func handleHorizontalScroll(dx: CGFloat, event: NSEvent) -> Bool {
        guard window != nil, !isHiddenOrHasHiddenAncestor, isConversationLoaded else { return false }
        let pt = viewportPoint(for: event)
        if controller.conversationHScroll(dx: dx, at: pt) {
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            canvasView.render(scale: scale, immediate: true)
            return true
        }
        return false
    }

    func scrollToBottom(animated: Bool) {
        let clipView = scrollView.contentView
        let viewportH = max(clipView.bounds.height, bounds.height)
        let maxY = max(0, measuredContentHeight - viewportH)
        setScrollOriginY(maxY, animated: animated)
    }

    private func setScrollOriginY(_ targetY: CGFloat, animated: Bool) {
        let clipView = scrollView.contentView
        let viewportH = max(clipView.bounds.height, bounds.height)
        let maxY = max(0, measuredContentHeight - viewportH)
        let clampedY = min(max(targetY, 0), maxY)
        let origin = NSPoint(x: 0, y: clampedY)
        isProgrammaticScroll = true
        programmaticScrollUntil = max(
            programmaticScrollUntil,
            CACurrentMediaTime() + (animated ? 0.25 : 0.14)
        )
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.allowsImplicitAnimation = true
                clipView.animator().setBoundsOrigin(origin)
            }
        } else {
            clipView.setBoundsOrigin(origin)
        }
        isProgrammaticScroll = false
        scrollView.reflectScrolledClipView(clipView)
        controller.conversationSetScrollY(clipView.bounds.origin.y)
        if window != nil, !isHiddenOrHasHiddenAncestor, bounds.width >= 1, bounds.height >= 1 {
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            canvasView.render(scale: scale, immediate: true)
        }
        reportScrollMetricsIfChanged()
    }

    private func scrollToSearchMatch(at index: Int, animated: Bool) {
        guard bounds.width >= 1, bounds.height >= 1 else { return }
        guard let rect = controller.conversationSearchMatchRect(at: index) else { return }
        let clipView = scrollView.contentView
        let vis = clipView.bounds
        let comfortInset = min(56, vis.height * 0.22)
        let comfort = vis.insetBy(dx: 0, dy: comfortInset)
        if !comfort.contains(rect) {
            let targetY = rect.midY - vis.height * 0.38
            setScrollOriginY(targetY, animated: animated)
        } else {
            syncViewportSizeAndRender(immediate: true)
        }
    }

    private func activeAnchoredTurnID() -> String? {
        guard let id = anchoredTurnID, CACurrentMediaTime() < anchoredTurnExpiresAt else {
            return nil
        }
        return id
    }

    private func clearTurnAnchor() {
        anchoredTurnID = nil
        anchoredTurnExpiresAt = 0
    }

    @discardableResult
    private func scrollToTurn(id turnID: String, animated: Bool, restartFlash: Bool = true) -> Bool {
        guard bounds.width >= 1, bounds.height >= 1 else { return false }
        let w = bounds.width
        if abs(lastMeasuredWidth - w) > 0.5 {
            remeasureDocumentHeight(width: w)
        }
        guard let topY = controller.conversationTurnTopY(forTurnID: turnID) else { return false }
        let targetY = max(0, topY - 18)
        setScrollOriginY(targetY, animated: animated)
        if restartFlash {
            anchoredTurnID = turnID
            anchoredTurnExpiresAt = CACurrentMediaTime() + 1.35
            if hasPresentedFirstFrame {
                pendingFlashTurnID = nil
                deferredFlashWork?.cancel()
                deferredFlashWork = nil
                flashPromptBubble(forTurnID: turnID)
            } else {
                // Defer the flash until after frame 1 paints on screen so opening a
                // session directly to a turn never swallows the animation during mount.
                pendingFlashTurnID = turnID
            }
        } else if !promptFlashView.isHidden,
                  let rect = controller.conversationTurnPromptRect(forTurnID: turnID),
                  rect.width > 0, rect.height > 0 {
            promptFlashView.updateRect(rect)
        }
        return true
    }

    private func scheduleDeferredPromptFlash() {
        guard pendingFlashTurnID != nil, deferredFlashWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.window != nil, let turnID = self.pendingFlashTurnID else {
                return
            }
            self.pendingFlashTurnID = nil
            self.deferredFlashWork = nil
            self.anchoredTurnID = turnID
            self.anchoredTurnExpiresAt = CACurrentMediaTime() + 1.35
            self.flashPromptBubble(forTurnID: turnID)
        }
        deferredFlashWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    /// Briefly flashes the user prompt bubble of `turnID` with a warm amber
    /// horizontal gradient fill, luminous golden border, soft glow, and smooth
    /// 2-pulse breathing curve over 1.1s.
    private func flashPromptBubble(forTurnID turnID: String) {
        guard let rect = controller.conversationTurnPromptRect(forTurnID: turnID),
              rect.width > 0, rect.height > 0 else {
            promptFlashView.cancel()
            return
        }
        let isDark = loadedIsDark
            ?? (effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        promptFlashView.flash(at: rect, isDark: isDark)
    }

    private func cancelPromptFlash() {
        clearTurnAnchor()
        pendingFlashTurnID = nil
        deferredFlashWork?.cancel()
        deferredFlashWork = nil
        promptFlashView.cancel()
    }

    var promptFlashIsActiveOrPendingForTesting: Bool {
        !promptFlashView.isHidden || pendingFlashTurnID != nil || pendingScrollToTurnID != nil
    }

    var promptFlashFrameForTesting: CGRect {
        promptFlashView.frame
    }

    var renderedSurfacePixelSizeForTesting: (width: Int, height: Int) {
        canvasView.renderedSurfacePixelSize
    }

    private func reportScrollMetricsIfChanged() {
        let clipView = scrollView.contentView
        let viewportH = max(clipView.bounds.height, bounds.height)
        let offsetY = clipView.bounds.origin.y

        if let onActiveTurnIndexChange, isConversationLoaded {
            // Probe slightly below the top edge so a turn becomes active as
            // soon as its header enters the upper reading band; pin to the last
            // turn when scrolled all the way to the bottom.
            let maxY = max(0, measuredContentHeight - viewportH)
            let probeY: CGFloat = (maxY > 4 && offsetY >= maxY - 4)
                ? measuredContentHeight
                : offsetY + min(96, viewportH * 0.25)
            let activeIndex = controller.conversationActiveTurnIndex(atY: probeY)
            if activeIndex != lastReportedActiveTurnIndex {
                lastReportedActiveTurnIndex = activeIndex
                DispatchQueue.main.async {
                    onActiveTurnIndexChange(activeIndex)
                }
            }
        }

        guard let onScrollMetricsChange else { return }
        let metrics = WincConversationScrollMetrics(
            contentOffsetY: offsetY,
            contentHeight: measuredContentHeight,
            viewportHeight: viewportH
        )
        if let prev = lastReportedMetrics,
           abs(prev.contentOffsetY - metrics.contentOffsetY) < 0.5,
           abs(prev.contentHeight - metrics.contentHeight) < 0.5,
           abs(prev.viewportHeight - metrics.viewportHeight) < 0.5 {
            return
        }
        lastReportedMetrics = metrics
        DispatchQueue.main.async {
            onScrollMetricsChange(metrics)
        }
    }

    private func reportSearchStateIfNeeded(
        query: String,
        options: AgentSessionSearchOptions,
        count: Int,
        hasError: Bool
    ) {
        guard let onSearchStateChange else { return }
        let key = "\(query)\u{0}\(options.matchCase)\u{0}\(options.matchWholeWord)\u{0}\(options.useRegularExpression)\u{0}\(loadedRevision)"
        guard lastReportedSearchKey != key
            || lastReportedSearchCount != count
            || lastReportedSearchError != hasError else {
            return
        }
        lastReportedSearchKey = key
        lastReportedSearchCount = count
        lastReportedSearchError = hasError
        DispatchQueue.main.async {
            onSearchStateChange(count, hasError)
        }
    }

    // MARK: - Idle-Zero Spinner Timer

    private func updateSpinnerTimerIfNeeded() {
        let shouldRun = window != nil && !isHiddenOrHasHiddenAncestor && controller.conversationHasSpinner()
        if shouldRun && spinnerTimer == nil {
            spinnerTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tickSpinner()
                }
            }
        } else if !shouldRun {
            stopSpinnerTimer()
        }
    }

    private func stopSpinnerTimer() {
        spinnerTimer?.invalidate()
        spinnerTimer = nil
    }

    private func tickSpinner() {
        guard window != nil, !isHiddenOrHasHiddenAncestor, controller.conversationHasSpinner() else {
            stopSpinnerTimer()
            return
        }
        spinnerPhase += 0.22
        if spinnerPhase > Float.pi * 2 {
            spinnerPhase -= Float.pi * 2
        }
        controller.conversationSetSpinnerPhase(spinnerPhase)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        canvasView.render(scale: scale, immediate: false)
    }

    // MARK: - Pointer, Selection, & Context Menu Delegation

    func viewportPoint(for event: NSEvent) -> CGPoint {
        canvasView.convert(event.locationInWindow, from: nil)
    }

    func renderAfterInteraction(immediate: Bool = true) {
        guard window != nil, !isHiddenOrHasHiddenAncestor, bounds.width >= 1, bounds.height >= 1 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        canvasView.render(scale: scale, immediate: immediate)
    }

    /// Re-measures document height and syncs scroll geometry after a mouse-up
    /// interaction so in-engine layout changes (such as expanding or collapsing
    /// a Markdown `<details>` disclosure block) immediately update scrollable
    /// bounds, scrollbar state, and search match counts.
    func syncAfterMouseUp() {
        guard window != nil, bounds.width >= 1, bounds.height >= 1 else { return }
        if isConversationLoaded {
            let previousHeight = measuredContentHeight
            remeasureDocumentHeight(width: bounds.width)
            if abs(measuredContentHeight - previousHeight) > 0.5 {
                let clipView = scrollView.contentView
                let viewportH = max(clipView.bounds.height, bounds.height)
                let maxY = max(0, measuredContentHeight - viewportH)
                let clampedY = min(max(clipView.bounds.origin.y, 0), maxY)
                if abs(clampedY - clipView.bounds.origin.y) > 0.5 {
                    clipView.setBoundsOrigin(NSPoint(x: 0, y: clampedY))
                }
                scrollView.reflectScrolledClipView(clipView)
                controller.conversationSetScrollY(clipView.bounds.origin.y)
                reportScrollMetricsIfChanged()
            }
            if !loadedSearchQuery.isEmpty {
                let count = controller.conversationSearchMatchCount()
                let hasError = controller.handle.map { winc_embed_status($0).search_has_error } ?? false
                reportSearchStateIfNeeded(
                    query: loadedSearchQuery,
                    options: loadedSearchOptions,
                    count: count,
                    hasError: hasError
                )
            }
        }
        renderAfterInteraction(immediate: true)
    }

    func drainAndDispatchActions() {
        let rawActions = controller.drainRawActions()
        for (kind, payload) in rawActions {
            if let action = WincConversationAction.parse(kind: kind, payload: payload) {
                onAction?(action)
            }
        }
    }

    func buildContextMenu(at viewportPt: CGPoint) -> NSMenu {
        let raw = controller.conversationHitContext(at: viewportPt)
        let hoveredCode = controller.conversationHoveredCode()
        let target = WincConversationContextTarget.parse(raw, hoveredCode: hoveredCode)
        let selected = controller.copySelection()
        if let builder = contextMenuBuilder {
            return builder(target, selected) { [weak self] in
                self?.selectAllAndRender()
            }
        }
        let menu = NSMenu()
        let copyItem = NSMenuItem(
            title: String(localized: "Copy"),
            action: #selector(WincConversationDocumentNSView.copy(_:)),
            keyEquivalent: ""
        )
        copyItem.target = documentView
        copyItem.isEnabled = !(selected?.isEmpty ?? true)
        menu.addItem(copyItem)

        let selectAllItem = NSMenuItem(
            title: String(localized: "Select All"),
            action: #selector(WincConversationDocumentNSView.selectAll(_:)),
            keyEquivalent: ""
        )
        selectAllItem.target = documentView
        menu.addItem(selectAllItem)
        return menu
    }

    func selectAllAndRender() {
        controller.selectAll()
        renderAfterInteraction(immediate: true)
    }
}

// MARK: - Viewport-Sized Double-Buffered IOSurface Canvas

@MainActor
private final class WincConversationCanvasNSView: NSView {
    private let controller: WincEditorController
    private var surfaces: [IOSurfaceRef] = []
    private var surfaceWidth = 0
    private var surfaceHeight = 0
    private var surfaceIndex = 0
    private var pendingScale: CGFloat = 2.0

    init(controller: WincEditorController) {
        self.controller = controller
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.contentsGravity = .topLeft
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Let the transparent NSScrollView above receive all events.
        nil
    }

    var hasAllocatedSurfaces: Bool {
        !surfaces.isEmpty || layer?.contents != nil
    }

    var renderedSurfacePixelSize: (width: Int, height: Int) {
        guard !surfaces.isEmpty, layer?.contents != nil else { return (0, 0) }
        return (surfaceWidth, surfaceHeight)
    }

    static func expectedPixelSize(forBounds size: CGSize, scale: CGFloat) -> (width: Int, height: Int) {
        let w = max(Float(size.width), 1.0)
        let h = max(Float(size.height), 1.0)
        let s = min(max(Float(scale), 1.0), 4.0)
        return (max(Int(UInt32(w * s)), 1), max(Int(UInt32(h * s)), 1))
    }

    func hasMatchingSurfaces(forBounds size: CGSize, scale: CGFloat) -> Bool {
        guard !surfaces.isEmpty, layer?.contents != nil else { return false }
        let expected = Self.expectedPixelSize(forBounds: size, scale: scale)
        return surfaceWidth == expected.width && surfaceHeight == expected.height
    }

    func releaseSurfaces() {
        layer?.contents = nil
        surfaces.removeAll()
        surfaceWidth = 0
        surfaceHeight = 0
        surfaceIndex = 0
    }

    private var isEffectivelyHidden: Bool {
        // AppKit updates `isHiddenOrHasHiddenAncestor` pre-order during
        // `viewDidUnhide()`, so when `WincConversationContainerNSView` restores
        // synchronously inside its own `viewDidUnhide()`, this child view's
        // cached flag is still `true` until AppKit descends into it.
        isHidden || (superview?.isHiddenOrHasHiddenAncestor ?? false)
    }

    func render(scale: CGFloat, immediate: Bool) {
        guard window != nil, !isEffectivelyHidden, bounds.width >= 1, bounds.height >= 1 else {
            return
        }
        pendingScale = scale
        if immediate {
            performRender(scale: scale)
        } else {
            needsDisplay = true
        }
    }

    override func updateLayer() {
        performRender(scale: pendingScale)
    }

    private func performRender(scale: CGFloat) {
        guard window != nil, !isEffectivelyHidden, let handle = controller.handle, let layer else { return }
        guard bounds.width >= 1, bounds.height >= 1 else { return }
        let resolvedScale = window?.backingScaleFactor ?? scale
        pendingScale = resolvedScale
        // Ensure the Rust offscreen framebuffer matches the live viewport
        // before rasterizing (e.g. after offscreen 1x1 reclamation).
        // `WincEmbed::resize` is an O(1) no-op when pixels and scale match.
        controller.resize(width: bounds.width, height: bounds.height, scale: resolvedScale)
        guard winc_embed_render(handle) else { return }

        var pixelsPtr: UnsafePointer<UInt32>?
        var pixelW: UInt32 = 0
        var pixelH: UInt32 = 0
        guard winc_embed_pixels(handle, &pixelsPtr, &pixelW, &pixelH),
              let src = pixelsPtr,
              pixelW > 0,
              pixelH > 0 else { return }

        let w = Int(pixelW)
        let h = Int(pixelH)
        ensureSurfaces(width: w, height: h)
        guard !surfaces.isEmpty else { return }

        surfaceIndex = (surfaceIndex + 1) % surfaces.count
        let surface = surfaces[surfaceIndex]

        IOSurfaceLock(surface, [], nil)
        let base = IOSurfaceGetBaseAddress(surface)
        let dstBytesPerRow = IOSurfaceGetBytesPerRow(surface)
        let srcBytesPerRow = w * MemoryLayout<UInt32>.stride
        let srcRaw = UnsafeRawPointer(src)
        if dstBytesPerRow == srcBytesPerRow {
            memcpy(base, srcRaw, srcBytesPerRow * h)
        } else {
            for row in 0..<h {
                memcpy(
                    base.advanced(by: row * dstBytesPerRow),
                    srcRaw.advanced(by: row * srcBytesPerRow),
                    srcBytesPerRow
                )
            }
        }
        IOSurfaceUnlock(surface, [], nil)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contentsScale = scale
        layer.contents = surface
        CATransaction.commit()
    }

    private func ensureSurfaces(width: Int, height: Int) {
        guard width != surfaceWidth || height != surfaceHeight || surfaces.count < 2 else {
            return
        }
        surfaces.removeAll()
        surfaceWidth = width
        surfaceHeight = height
        surfaceIndex = 0

        let bytesPerElement = 4
        let bytesPerRow = ((width * bytesPerElement) + 63) & ~63
        let allocSize = bytesPerRow * height
        let properties: [CFString: Any] = [
            kIOSurfaceWidth: width,
            kIOSurfaceHeight: height,
            kIOSurfaceBytesPerElement: bytesPerElement,
            kIOSurfaceBytesPerRow: bytesPerRow,
            kIOSurfaceAllocSize: allocSize,
            kIOSurfacePixelFormat: Int(kCVPixelFormatType_32BGRA),
        ]
        for _ in 0..<2 {
            if let surface = IOSurfaceCreate(properties as CFDictionary) {
                surfaces.append(surface)
            }
        }
    }
}

// MARK: - Transparent ScrollView & Zero-Backing-Store Document Event Responder

@MainActor
private final class WincConversationScrollView: NSScrollView {
    var horizontalScrollHandler: ((CGFloat, NSEvent) -> Bool)?

    override func scrollWheel(with event: NSEvent) {
        let absX = abs(event.scrollingDeltaX)
        let absY = abs(event.scrollingDeltaY)
        if absX > absY && absX > 0.1 {
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 28.0
            let dx = -event.scrollingDeltaX * scale
            if horizontalScrollHandler?(dx, event) == true {
                return
            }
        }
        super.scrollWheel(with: event)
    }
}

@MainActor
private final class WincConversationDocumentNSView: NSView, NSUserInterfaceValidations {
    weak var owner: WincConversationContainerNSView?

    private var trackingArea: NSTrackingArea?
    private var activeCursor: WincEditorCursorKind = .arrow
    private var isMouseDragging = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var wantsUpdateLayer: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Intentionally empty: zero pixel backing store even when document height is huge.
    override func updateLayer() {}

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(visibleRect, cursor: activeCursor.nsCursor)
    }

    private func applyCursorIfNeeded() {
        guard let handle = owner?.controller.handle else { return }
        let kind = WincEditorCursorKind(winc_embed_status(handle).cursor_kind)
        if kind != activeCursor {
            activeCursor = kind
            kind.nsCursor.set()
            window?.invalidateCursorRects(for: self)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        guard let owner, let handle = owner.controller.handle else { return }
        let pt = owner.viewportPoint(for: event)
        winc_embed_mouse_move(handle, Float(pt.x), Float(pt.y))
        applyCursorIfNeeded()
        // Coalesced hover repaint so hover pills/rows/copy buttons respond smoothly.
        owner.renderAfterInteraction(immediate: false)
    }

    override func mouseExited(with event: NSEvent) {
        guard let owner, let handle = owner.controller.handle else { return }
        winc_embed_mouse_move(handle, -1000, -1000)
        if activeCursor != .arrow {
            activeCursor = .arrow
            window?.invalidateCursorRects(for: self)
        }
        owner.renderAfterInteraction(immediate: false)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let owner, let handle = owner.controller.handle else { return }
        let pt = owner.viewportPoint(for: event)
        let shift = event.modifierFlags.contains(.shift)
        isMouseDragging = true
        winc_embed_mouse_down(
            handle,
            Float(pt.x),
            Float(pt.y),
            UInt32(max(event.clickCount, 1)),
            shift
        )
        owner.drainAndDispatchActions()
        applyCursorIfNeeded()
        owner.renderAfterInteraction(immediate: true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isMouseDragging, let owner, let handle = owner.controller.handle else { return }
        // Native NSScrollView autoscroll when dragging past the top or bottom edge!
        autoscroll(with: event)
        let pt = owner.viewportPoint(for: event)
        winc_embed_mouse_drag(handle, Float(pt.x), Float(pt.y))
        owner.renderAfterInteraction(immediate: true)
    }

    override func mouseUp(with event: NSEvent) {
        guard isMouseDragging, let owner, let handle = owner.controller.handle else { return }
        isMouseDragging = false
        winc_embed_mouse_up(handle)
        owner.drainAndDispatchActions()
        owner.syncAfterMouseUp()
        applyCursorIfNeeded()
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        // Preserve selection visually while clicking inside search bar or toolbar;
        // Escape explicitly clears selection.
        return ok
    }

    var hasActiveSelection: Bool {
        owner?.controller.handle.map { winc_embed_status($0).has_selection } ?? false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if mods.isEmpty, event.keyCode == 53, hasActiveSelection {
            owner?.controller.clearSelection()
            owner?.renderAfterInteraction(immediate: true)
            return true
        }
        if mods == .command {
            let key = event.charactersIgnoringModifiers?.lowercased()
            if key == "c", hasActiveSelection {
                copy(nil)
                return true
            }
            if key == "a" {
                selectAll(nil)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           hasActiveSelection {
            owner?.controller.clearSelection()
            owner?.renderAfterInteraction(immediate: true)
            return
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        guard let owner else { return nil }
        let pt = owner.viewportPoint(for: event)
        if let handle = owner.controller.handle {
            winc_embed_mouse_move(handle, Float(pt.x), Float(pt.y))
            owner.renderAfterInteraction(immediate: true)
        }
        return owner.buildContextMenu(at: pt)
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)):
            return hasActiveSelection
        case #selector(selectAll(_:)):
            return owner != nil
        default:
            return false
        }
    }

    @objc func copy(_ sender: Any?) {
        guard let text = owner?.controller.copySelection(), !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc override func selectAll(_ sender: Any?) {
        owner?.selectAllAndRender()
    }
}

/// Non-interactive flipped overlay mounted directly inside `documentView` so
/// it aligns pixel-for-pixel in top-down document coordinates with the target
/// turn's user prompt bubble and scrolls in lockstep with `NSScrollView`.
///
/// Renders a warm amber/gold horizontal gradient fill, gradient border, and
/// soft outer glow with a smooth 2-pulse breathing curve over 1.1s. Animates a
/// dedicated child `pulseLayer` rather than the AppKit-owned backing layer so
/// `NSView.alphaValue` layout synchronization never clobbers the pulse.
@MainActor
private final class WincPromptFlashOverlayNSView: NSView {
    private let pulseLayer = CALayer()
    private let glowLayer = CAShapeLayer()
    private let fillGradientLayer = CAGradientLayer()
    private let borderGradientLayer = CAGradientLayer()
    private let borderMaskLayer = CAShapeLayer()
    private var dismissWork: DispatchWorkItem?
    private var currentRadius: CGFloat = 16

    deinit {
        dismissWork?.cancel()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        pulseLayer.masksToBounds = false
        pulseLayer.opacity = 0

        glowLayer.fillColor = NSColor.clear.cgColor
        glowLayer.strokeColor = NSColor.clear.cgColor
        glowLayer.shadowOffset = .zero
        pulseLayer.addSublayer(glowLayer)

        fillGradientLayer.startPoint = CGPoint(x: 0, y: 0.5)
        fillGradientLayer.endPoint = CGPoint(x: 1, y: 0.5)
        fillGradientLayer.locations = [0.0, 0.55, 1.0]
        fillGradientLayer.cornerCurve = .continuous
        fillGradientLayer.masksToBounds = true
        pulseLayer.addSublayer(fillGradientLayer)

        borderGradientLayer.startPoint = CGPoint(x: 0, y: 0.5)
        borderGradientLayer.endPoint = CGPoint(x: 1, y: 0.5)
        borderGradientLayer.locations = [0.0, 0.55, 1.0]
        borderMaskLayer.fillColor = nil
        borderMaskLayer.strokeColor = NSColor.white.cgColor
        borderMaskLayer.lineWidth = 2.0
        borderGradientLayer.mask = borderMaskLayer
        pulseLayer.addSublayer(borderGradientLayer)

        ensurePulseLayerAttached()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func ensurePulseLayerAttached() {
        wantsLayer = true
        guard let root = layer else { return }
        root.masksToBounds = false
        if pulseLayer.superlayer !== root {
            pulseLayer.removeFromSuperlayer()
            root.addSublayer(pulseLayer)
        }
    }

    func flash(at rect: CGRect, isDark: Bool) {
        dismissWork?.cancel()
        dismissWork = nil
        ensurePulseLayerAttached()
        pulseLayer.removeAnimation(forKey: "promptFlashOpacity")

        applyPalette(isDark: isDark)
        updateRect(rect)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        isHidden = false
        pulseLayer.opacity = 0
        CATransaction.commit()

        let anim = CAKeyframeAnimation(keyPath: "opacity")
        anim.values = [0.0, 1.0, 0.20, 0.84, 0.0]
        anim.keyTimes = [0.0, 0.12, 0.36, 0.58, 1.0]
        anim.timingFunctions = [
            CAMediaTimingFunction(name: .easeOut),
            CAMediaTimingFunction(name: .easeInEaseOut),
            CAMediaTimingFunction(name: .easeInEaseOut),
            CAMediaTimingFunction(name: .easeOut),
        ]
        anim.duration = 1.1
        anim.fillMode = .forwards
        anim.isRemovedOnCompletion = false
        pulseLayer.add(anim, forKey: "promptFlashOpacity")

        let work = DispatchWorkItem { [weak self] in
            self?.cancel()
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.14, execute: work)
    }

    func updateRect(_ rect: CGRect) {
        ensurePulseLayerAttached()
        let radius = min(16, min(rect.width, rect.height) * 0.5)
        currentRadius = radius
        frame = rect
        let localBounds = CGRect(origin: .zero, size: rect.size)
        let strokeBounds = localBounds.insetBy(dx: 1.0, dy: 1.0)
        let strokeRadius = max(0, radius - 1.0)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pulseLayer.frame = localBounds
        glowLayer.frame = localBounds
        let glowPath = CGPath(
            roundedRect: localBounds,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )
        glowLayer.path = glowPath
        glowLayer.shadowPath = glowPath

        fillGradientLayer.frame = localBounds
        fillGradientLayer.cornerRadius = radius

        borderGradientLayer.frame = localBounds
        borderMaskLayer.frame = localBounds
        borderMaskLayer.path = CGPath(
            roundedRect: strokeBounds,
            cornerWidth: strokeRadius,
            cornerHeight: strokeRadius,
            transform: nil
        )
        CATransaction.commit()
    }

    func cancel() {
        dismissWork?.cancel()
        dismissWork = nil
        pulseLayer.removeAnimation(forKey: "promptFlashOpacity")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pulseLayer.opacity = 0
        isHidden = true
        CATransaction.commit()
    }

    private func applyPalette(isDark: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isDark {
            fillGradientLayer.colors = [
                NSColor(srgbRed: 0.96, green: 0.78, blue: 0.28, alpha: 0.44).cgColor,
                NSColor(srgbRed: 0.94, green: 0.74, blue: 0.24, alpha: 0.26).cgColor,
                NSColor(srgbRed: 0.92, green: 0.70, blue: 0.22, alpha: 0.13).cgColor,
            ]
            borderGradientLayer.colors = [
                NSColor(srgbRed: 1.00, green: 0.85, blue: 0.40, alpha: 0.96).cgColor,
                NSColor(srgbRed: 0.96, green: 0.77, blue: 0.27, alpha: 0.76).cgColor,
                NSColor(srgbRed: 0.92, green: 0.70, blue: 0.20, alpha: 0.42).cgColor,
            ]
            glowLayer.shadowColor = NSColor(srgbRed: 0.96, green: 0.76, blue: 0.24, alpha: 0.70).cgColor
            glowLayer.shadowRadius = 10
            glowLayer.shadowOpacity = 0.75
        } else {
            fillGradientLayer.colors = [
                NSColor(srgbRed: 0.92, green: 0.66, blue: 0.10, alpha: 0.34).cgColor,
                NSColor(srgbRed: 0.92, green: 0.66, blue: 0.10, alpha: 0.20).cgColor,
                NSColor(srgbRed: 0.92, green: 0.66, blue: 0.10, alpha: 0.09).cgColor,
            ]
            borderGradientLayer.colors = [
                NSColor(srgbRed: 0.86, green: 0.58, blue: 0.05, alpha: 0.94).cgColor,
                NSColor(srgbRed: 0.84, green: 0.55, blue: 0.05, alpha: 0.72).cgColor,
                NSColor(srgbRed: 0.80, green: 0.52, blue: 0.04, alpha: 0.40).cgColor,
            ]
            glowLayer.shadowColor = NSColor(srgbRed: 0.90, green: 0.62, blue: 0.08, alpha: 0.50).cgColor
            glowLayer.shadowRadius = 8
            glowLayer.shadowOpacity = 0.60
        }
        CATransaction.commit()
    }
}
