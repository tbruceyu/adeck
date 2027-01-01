import AppKit
import CoreVideo
import IOSurface
import QuartzCore
import SwiftUI

/// SwiftUI view that renders Markdown inline using Winc's native Rust Markdown
/// typesetter (`winc-embed` in `inline_mode`) with smooth cross-block drag
/// selection, native GFM tables (including horizontal scrolling), syntax-highlighted
/// fenced code blocks, clickable links, and viewport-virtualized `IOSurface` backing.
struct WincInlineMarkdownView: NSViewRepresentable {
    let markdown: String
    var copyableMarkdown: String? = nil
    var baseDirectory: String? = nil
    let isDark: Bool
    var backgroundRGB: UInt32? = nil
    var fontSize: Float = 13.5
    var searchQuery: String = ""
    var searchOptions: AgentSessionSearchOptions = AgentSessionSearchOptions()
    var activeSearchMatchIndex: Int? = nil
    var searchScrollToken: Int = 0
    var onSearchMatchCountChange: ((Int) -> Void)? = nil
    var onHostAction: ((WincEditorHostAction) -> Void)? = nil

    private static let fallbackWidth: CGFloat = 560
    private static let minWidth: CGFloat = 120
    private static let maxWidth: CGFloat = 2400

    func makeNSView(context: Context) -> WincInlineMarkdownNSView {
        let view = WincInlineMarkdownNSView(fontSize: fontSize)
        applyConfiguration(to: view)
        return view
    }

    func updateNSView(_ nsView: WincInlineMarkdownNSView, context: Context) {
        applyConfiguration(to: nsView)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: WincInlineMarkdownNSView,
        context: Context
    ) -> CGSize? {
        // Keep sizeThatFits strictly pure and finite: never read mutable AppKit
        // bounds or pass `.infinity` into Rust measurement, which causes SwiftUI
        // LazyVStack layout oscillation.
        let width: CGFloat
        if let rawWidth = proposal.width, rawWidth.isFinite, rawWidth > 0 {
            width = min(max(rawWidth, Self.minWidth), Self.maxWidth).rounded(.down)
        } else {
            width = Self.fallbackWidth
        }
        let height = nsView.measureHeight(forWidth: width)
        return CGSize(width: width, height: max(height, 18))
    }

    static func dismantleNSView(_ nsView: WincInlineMarkdownNSView, coordinator: ()) {
        nsView.teardown()
    }

    private func applyConfiguration(to view: WincInlineMarkdownNSView) {
        view.configure(
            markdown: markdown,
            copyableMarkdown: copyableMarkdown,
            baseDirectory: baseDirectory,
            isDark: isDark,
            backgroundRGB: backgroundRGB,
            searchQuery: searchQuery,
            searchOptions: searchOptions,
            activeSearchMatchIndex: activeSearchMatchIndex,
            searchScrollToken: searchScrollToken,
            onSearchMatchCountChange: onSearchMatchCountChange,
            onHostAction: onHostAction
        )
    }
}

/// Native AppKit view backing `WincInlineMarkdownView`.
///
/// Renders only the visible slice (plus vertical overscan) into a double-buffered
/// `IOSurface` sublayer inside AppKit's coalesced `updateLayer()` pass so even
/// very long or rapidly streaming Agent responses never block SwiftUI's layout
/// transactions or hold large offscreen pixel buffers.
@MainActor
final class WincInlineMarkdownNSView: NSView, NSUserInterfaceValidations, WincReclaimableRenderView {
    private static let fullRenderHeightLimit: CGFloat = 1800
    private static let verticalOverscan: CGFloat = 512
    private static let sliceStride: CGFloat = 256
    private static let offscreenEvictionMargin: CGFloat = 1200

    private let controller: WincEditorController
    private let contentLayer = CALayer()

    private var surfaces: [IOSurfaceRef] = []
    private var surfaceWidth: Int = 0
    private var surfaceHeight: Int = 0
    private var surfaceIndex: Int = 0

    private var loadedMarkdown: String?
    private var copyableMarkdown: String?
    private var loadedBaseDirectory: String?
    private var loadedIsDark: Bool?
    private var loadedBackgroundRGB: UInt32?
    private var loadedSearchQuery: String = ""
    private var loadedSearchOptions = AgentSessionSearchOptions()
    private var loadedActiveSearchMatchIndex: Int?
    private var lastSearchScrollToken: Int = 0
    private var pendingScrollToActiveMatch = false
    private var onSearchMatchCountChange: ((Int) -> Void)?
    private var lastReportedSearchKey: String?
    private var lastReportedSearchCount: Int?

    private var cachedHeightWidth: CGFloat = -1
    private var cachedHeight: CGFloat = 18

    private var renderedSlice: CGRect = .zero
    private var renderedScale: CGFloat = 0
    private var needsRender = true

    private var pointerTrackingArea: NSTrackingArea?
    private var activeCursor: WincEditorCursorKind = .iBeam
    private var isMouseDragging = false
    private weak var observedClipView: NSClipView?

    init(fontSize: Float) {
        // Start with a 1x1 offscreen buffer until the view is actually visible on screen.
        self.controller = WincEditorController(
            fontSize: fontSize,
            initialSize: CGSize(width: 1, height: 1)
        )
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = true

        contentLayer.contentsGravity = .topLeft
        contentLayer.masksToBounds = true
        layer?.addSublayer(contentLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: cachedHeight)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    func teardown() {
        detachScrollObserver()
        controller.onHostAction = nil
        onSearchMatchCountChange = nil
        pendingScrollToActiveMatch = false
        releasePixelBuffers()
    }

    private func releasePixelBuffers() {
        surfaces.removeAll()
        surfaceWidth = 0
        surfaceHeight = 0
        surfaceIndex = 0
        renderedSlice = .zero
        renderedScale = 0
        contentLayer.contents = nil
        controller.resize(width: 1, height: 1, scale: 1)
    }

    // MARK: - Configuration & Measurement

    func configure(
        markdown: String,
        copyableMarkdown: String?,
        baseDirectory: String?,
        isDark: Bool,
        backgroundRGB: UInt32?,
        searchQuery: String,
        searchOptions: AgentSessionSearchOptions,
        activeSearchMatchIndex: Int?,
        searchScrollToken: Int,
        onSearchMatchCountChange: ((Int) -> Void)?,
        onHostAction: ((WincEditorHostAction) -> Void)?
    ) {
        controller.onHostAction = onHostAction
        self.onSearchMatchCountChange = onSearchMatchCountChange
        self.copyableMarkdown = copyableMarkdown ?? markdown

        let themeChanged = loadedIsDark != isDark
        let bgChanged = loadedBackgroundRGB != backgroundRGB
        let contentChanged = loadedMarkdown != markdown || loadedBaseDirectory != baseDirectory
        let searchChanged = loadedSearchQuery != searchQuery || loadedSearchOptions != searchOptions
        let previousActiveMatch = loadedActiveSearchMatchIndex

        if themeChanged {
            loadedIsDark = isDark
            if let handle = controller.handle {
                winc_embed_set_theme(handle, isDark)
            }
            cachedHeightWidth = -1
            needsRender = true
        }

        if contentChanged {
            loadedMarkdown = markdown
            loadedBaseDirectory = baseDirectory
            loadedBackgroundRGB = backgroundRGB
            _ = controller.openMarkdownText(
                markdown,
                baseDirectory: baseDirectory,
                inlineMode: true,
                backgroundRGB: backgroundRGB,
                render: false
            )
            cachedHeightWidth = -1
            lastReportedSearchKey = nil
            lastReportedSearchCount = nil
            needsRender = true
        } else if bgChanged {
            loadedBackgroundRGB = backgroundRGB
            controller.setMarkdownBackground(rgb: backgroundRGB, render: false)
            needsRender = true
        }

        if themeChanged || bgChanged || contentChanged {
            updateLayerBackgroundColor(isDark: isDark, backgroundRGB: backgroundRGB)
        }

        if searchChanged || (contentChanged && !searchQuery.isEmpty) {
            loadedSearchQuery = searchQuery
            loadedSearchOptions = searchOptions
            loadedActiveSearchMatchIndex = nil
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
            needsRender = true
        }

        if loadedActiveSearchMatchIndex != activeSearchMatchIndex {
            loadedActiveSearchMatchIndex = activeSearchMatchIndex
            controller.setMarkdownActiveSearchMatch(activeSearchMatchIndex)
            needsRender = true
        }

        if searchQuery.isEmpty {
            lastReportedSearchKey = nil
            lastReportedSearchCount = nil
            pendingScrollToActiveMatch = false
            lastSearchScrollToken = searchScrollToken
        } else {
            if cachedHeightWidth > 0 {
                reportSearchMatchCountIfNeeded()
            }
            let activeChanged = previousActiveMatch != activeSearchMatchIndex
            let tokenChanged = lastSearchScrollToken != searchScrollToken
            lastSearchScrollToken = searchScrollToken
            if activeSearchMatchIndex != nil, activeChanged || tokenChanged {
                scheduleScrollActiveMatchIntoView()
            } else if activeSearchMatchIndex == nil {
                pendingScrollToActiveMatch = false
            }
        }

        // Coalesce drawing into AppKit's next display pass (never synchronously inside updateNSView).
        if needsRender {
            needsDisplay = true
        }
    }

    func measureHeight(forWidth width: CGFloat) -> CGFloat {
        let safeWidth = width.isFinite ? min(max(width, 120), 2400) : 560
        let quantized = safeWidth.rounded(.down)
        if cachedHeightWidth > 0 && abs(cachedHeightWidth - quantized) < 0.5 {
            if !loadedSearchQuery.isEmpty {
                reportSearchMatchCountIfNeeded()
            }
            return cachedHeight
        }
        let measured = controller.markdownContentHeight(forWidth: quantized)
        let safeHeight = measured.isFinite ? max(measured.rounded(.up), 18) : 18
        cachedHeightWidth = quantized
        cachedHeight = safeHeight
        if !loadedSearchQuery.isEmpty {
            reportSearchMatchCountIfNeeded()
        }
        return safeHeight
    }

    private func reportSearchMatchCountIfNeeded() {
        guard !loadedSearchQuery.isEmpty,
              let callback = onSearchMatchCountChange else { return }
        let key = "\(loadedSearchQuery)\u{0}\(loadedSearchOptions.matchCase)\u{0}\(loadedSearchOptions.matchWholeWord)\u{0}\(loadedSearchOptions.useRegularExpression)\u{0}\(loadedMarkdown?.count ?? 0)\u{0}\(loadedMarkdown?.hashValue ?? 0)"
        let count = controller.markdownSearchMatchCount()
        guard lastReportedSearchKey != key || lastReportedSearchCount != count else { return }
        lastReportedSearchKey = key
        lastReportedSearchCount = count
        DispatchQueue.main.async {
            callback(count)
        }
    }

    private func scheduleScrollActiveMatchIntoView() {
        pendingScrollToActiveMatch = true
        DispatchQueue.main.async { [weak self] in
            self?.scrollActiveMatchIntoView(animated: true)
        }
    }

    private func scrollActiveMatchIntoView(animated: Bool) {
        guard pendingScrollToActiveMatch,
              !loadedSearchQuery.isEmpty,
              let activeIndex = loadedActiveSearchMatchIndex else {
            pendingScrollToActiveMatch = false
            return
        }
        guard window != nil,
              bounds.width >= 1,
              let scrollView = enclosingScrollView,
              let documentView = scrollView.documentView else {
            return
        }
        if cachedHeightWidth <= 0 {
            _ = measureHeight(forWidth: bounds.width)
        }
        guard let localRect = controller.markdownSearchMatchRect(at: activeIndex) else {
            pendingScrollToActiveMatch = false
            return
        }

        pendingScrollToActiveMatch = false
        needsRender = true
        needsDisplay = true

        let clipView = scrollView.contentView
        let docRect = convert(localRect, to: documentView)
        let visibleBounds = clipView.bounds
        let comfortInsetY = min(48, visibleBounds.height * 0.2)
        let comfortRect = visibleBounds.insetBy(dx: 0, dy: comfortInsetY)
        if comfortRect.contains(docRect) {
            return
        }

        let targetY: CGFloat = if documentView.isFlipped {
            docRect.midY - visibleBounds.height * 0.40
        } else {
            docRect.midY - visibleBounds.height * 0.60
        }
        let minY = documentView.bounds.minY
        let maxY = max(minY, documentView.bounds.maxY - visibleBounds.height)
        let clampedY = min(max(targetY, minY), maxY)
        let targetOrigin = NSPoint(x: visibleBounds.origin.x, y: clampedY)

        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.allowsImplicitAnimation = true
                clipView.animator().setBoundsOrigin(targetOrigin)
            }
        } else {
            clipView.setBoundsOrigin(targetOrigin)
        }
        scrollView.reflectScrolledClipView(clipView)
    }

    private func updateLayerBackgroundColor(isDark: Bool, backgroundRGB: UInt32?) {
        let rgb = backgroundRGB ?? AdeckTerminalTheme.resolvedBackgroundRGB(isDark: isDark)
        let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
        let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
        let b = CGFloat(rgb & 0xFF) / 255.0
        layer?.backgroundColor = NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0).cgColor
    }

    // MARK: - Lifecycle & Scroll Virtualization

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        attachScrollObserverIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        attachScrollObserverIfNeeded()
        if window == nil {
            releasePixelBuffers()
        } else {
            needsRender = true
            needsDisplay = true
            if pendingScrollToActiveMatch {
                DispatchQueue.main.async { [weak self] in
                    self?.scrollActiveMatchIntoView(animated: false)
                }
            }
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
        let hadBuffers = !surfaces.isEmpty || contentLayer.contents != nil
        releasePixelBuffers()
        return hadBuffers
    }

    func restoreRenderBuffersIfNeeded() {
        guard window != nil, !isHiddenOrHasHiddenAncestor, bounds.width >= 1, bounds.height >= 1 else {
            return
        }
        guard surfaces.isEmpty || contentLayer.contents == nil else { return }
        needsRender = true
        renderIfNeeded(force: true)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsRender = true
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - frame.width) > 0.5
        let heightChanged = abs(newSize.height - frame.height) > 0.5
        super.setFrameSize(newSize)
        if widthChanged || heightChanged {
            needsRender = true
            needsDisplay = true
            if pendingScrollToActiveMatch, bounds.width >= 1 {
                DispatchQueue.main.async { [weak self] in
                    self?.scrollActiveMatchIntoView(animated: false)
                }
            }
        }
    }

    override func updateLayer() {
        renderIfNeeded(force: needsRender)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = pointerTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        pointerTrackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: activeCursor.nsCursor)
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok, let handle = controller.handle {
            if winc_embed_status(handle).has_selection {
                controller.clearSelection()
                needsRender = true
                needsDisplay = true
            }
        }
        return ok
    }

    private func attachScrollObserverIfNeeded() {
        let clipView = enclosingScrollView?.contentView
        guard clipView !== observedClipView else { return }
        detachScrollObserver()
        guard let clipView else { return }
        // Only observe bounds changes; avoid mutating SwiftUI's clip view frame notification settings.
        clipView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScrollBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: clipView
        )
        observedClipView = clipView
    }

    private func detachScrollObserver() {
        guard let observedClipView else { return }
        NotificationCenter.default.removeObserver(
            self,
            name: NSView.boundsDidChangeNotification,
            object: observedClipView
        )
        self.observedClipView = nil
    }

    @objc private func handleScrollBoundsDidChange(_ notification: Notification) {
        guard window != nil, !isHiddenOrHasHiddenAncestor, bounds.width >= 1, bounds.height >= 1 else { return }
        let vis = visibleRect.intersection(bounds)
        guard !vis.isEmpty, vis.width >= 1, vis.height >= 1 else {
            // Reclaim pixel buffers only once scrolled well outside the viewport so
            // brief momentum reversals near an edge never reallocate IOSurfaces.
            if !surfaces.isEmpty && bounds.height > Self.fullRenderHeightLimit,
               let clipView = observedClipView {
                let viewportInSelf = convert(clipView.bounds, from: clipView)
                let distanceAbove = bounds.minY - viewportInSelf.maxY
                let distanceBelow = viewportInSelf.minY - bounds.maxY
                if max(distanceAbove, distanceBelow) > Self.offscreenEvictionMargin {
                    releasePixelBuffers()
                }
            }
            return
        }
        if !sliceCovers(vis) {
            needsDisplay = true
        }
    }

    private func sliceCovers(_ visible: CGRect) -> Bool {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        return renderedSlice.width >= 1
            && abs(renderedSlice.width - bounds.width) < 0.5
            && abs(renderedScale - scale) < 0.01
            && visible.minY >= renderedSlice.minY - 0.5
            && visible.maxY <= renderedSlice.maxY + 0.5
    }

    private func computeTargetSlice(for visible: CGRect) -> CGRect {
        if bounds.height <= Self.fullRenderHeightLimit {
            return CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        }
        let rawTop = max(0, floor(visible.minY - Self.verticalOverscan))
        let top = floor(rawTop / Self.sliceStride) * Self.sliceStride
        let rawBottom = min(bounds.height, ceil(visible.maxY + Self.verticalOverscan))
        let quantizedBottom = min(bounds.height, ceil(rawBottom / Self.sliceStride) * Self.sliceStride)
        return CGRect(x: 0, y: top, width: bounds.width, height: max(1, quantizedBottom - top))
    }

    private func renderIfNeeded(force: Bool) {
        guard window != nil, !isHiddenOrHasHiddenAncestor, let handle = controller.handle else { return }
        guard bounds.width >= 1 && bounds.height >= 1 else { return }

        let vis = visibleRect.intersection(bounds)
        let effectiveVisible: CGRect
        if !vis.isEmpty && vis.width >= 1 && vis.height >= 1 {
            effectiveVisible = vis
        } else if force && bounds.height <= Self.fullRenderHeightLimit && renderedSlice.isEmpty {
            effectiveVisible = bounds
        } else {
            return
        }

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let covers = sliceCovers(effectiveVisible)
        if !force && !needsRender && covers {
            return
        }

        let targetSlice = (!covers || renderedSlice.isEmpty)
            ? computeTargetSlice(for: effectiveVisible)
            : renderedSlice

        controller.resize(width: targetSlice.width, height: targetSlice.height, scale: scale)
        controller.setMarkdownScrollY(targetSlice.minY)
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
        contentLayer.frame = targetSlice
        contentLayer.contentsScale = scale
        contentLayer.contents = surface
        CATransaction.commit()

        renderedSlice = targetSlice
        renderedScale = scale
        needsRender = false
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

    // MARK: - Pointer, Drag Selection, & Scroll Forwarding

    private func sliceCoordinates(for event: NSEvent) -> (x: Float, y: Float) {
        let pt = convert(event.locationInWindow, from: nil)
        return (Float(pt.x), Float(pt.y - renderedSlice.minY))
    }

    private func applyCursorIfNeeded() {
        guard let handle = controller.handle else { return }
        let kind = WincEditorCursorKind(winc_embed_status(handle).cursor_kind)
        if kind != activeCursor {
            activeCursor = kind
            kind.nsCursor.set()
            window?.invalidateCursorRects(for: self)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        guard let handle = controller.handle else { return }
        let previousCursor = activeCursor
        let pt = sliceCoordinates(for: event)
        winc_embed_mouse_move(handle, pt.x, pt.y)
        applyCursorIfNeeded()
        // Only repaint when hover enters, moves across, or leaves an interactive
        // Markdown element (links or code-block copy pills); plain-text motion
        // never alters rendered pixels.
        if activeCursor != previousCursor || activeCursor == .pointingHand {
            needsRender = true
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard let handle = controller.handle else { return }
        let previousCursor = activeCursor
        winc_embed_mouse_move(handle, -1000, -1000)
        if activeCursor != .arrow {
            activeCursor = .arrow
            window?.invalidateCursorRects(for: self)
        }
        if previousCursor == .pointingHand {
            needsRender = true
            needsDisplay = true
        }
    }

    private func syncHeightAfterInteractionIfNeeded() {
        guard bounds.width >= 1 else { return }
        let quantized = min(max(bounds.width, 120), 2400).rounded(.down)
        let measured = controller.markdownContentHeight(forWidth: quantized)
        let safeHeight = measured.isFinite ? max(measured.rounded(.up), 18) : 18
        guard abs(safeHeight - cachedHeight) > 0.5 else { return }
        cachedHeightWidth = quantized
        cachedHeight = safeHeight
        renderedSlice = .zero
        needsRender = true
        invalidateIntrinsicContentSize()
        if !loadedSearchQuery.isEmpty {
            reportSearchMatchCountIfNeeded()
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let handle = controller.handle else { return }
        renderIfNeeded(force: false)
        let pt = sliceCoordinates(for: event)
        let shift = event.modifierFlags.contains(.shift)
        isMouseDragging = true
        winc_embed_mouse_down(
            handle,
            pt.x,
            pt.y,
            UInt32(max(event.clickCount, 1)),
            shift
        )
        controller.drainHostActions()
        syncHeightAfterInteractionIfNeeded()
        renderIfNeeded(force: true)
        applyCursorIfNeeded()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isMouseDragging, let handle = controller.handle else { return }
        // Let the enclosing ScrollView auto-scroll seamlessly when dragging past the viewport edge.
        autoscroll(with: event)
        renderIfNeeded(force: false)
        let pt = sliceCoordinates(for: event)
        winc_embed_mouse_drag(handle, pt.x, pt.y)
        renderIfNeeded(force: true)
    }

    override func mouseUp(with event: NSEvent) {
        guard isMouseDragging, let handle = controller.handle else { return }
        isMouseDragging = false
        winc_embed_mouse_up(handle)
        controller.drainHostActions()
        renderIfNeeded(force: true)
    }

    override func scrollWheel(with event: NSEvent) {
        let absX = abs(event.scrollingDeltaX)
        let absY = abs(event.scrollingDeltaY)
        if absX > absY && absX > 0.1 {
            renderIfNeeded(force: false)
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 28.0
            let dx = -event.scrollingDeltaX * scale
            let pt = sliceCoordinates(for: event)
            if controller.markdownHScroll(dx: dx, at: CGPoint(x: CGFloat(pt.x), y: CGFloat(pt.y))) {
                renderIfNeeded(force: true)
                return
            }
        }
        // Always let vertical (and unhandled horizontal) scroll flow natively to the outer ScrollView.
        super.scrollWheel(with: event)
    }

    // MARK: - Keyboard & Context Menu

    var hasActiveSelection: Bool {
        controller.handle.map { winc_embed_status($0).has_selection } ?? false
    }

    func clearActiveSelection() {
        controller.clearSelection()
        renderIfNeeded(force: true)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if mods.isEmpty, event.keyCode == 53, hasActiveSelection {
            clearActiveSelection()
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
            clearActiveSelection()
            return
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        let menu = NSMenu()

        let hasSelection = controller.handle.map { winc_embed_status($0).has_selection } ?? false
        let copyItem = NSMenuItem(
            title: String(localized: "Copy"),
            action: #selector(copy(_:)),
            keyEquivalent: ""
        )
        copyItem.target = self
        copyItem.isEnabled = hasSelection
        menu.addItem(copyItem)

        let copyAllItem = NSMenuItem(
            title: String(localized: "Copy Markdown"),
            action: #selector(copyAllMarkdown(_:)),
            keyEquivalent: ""
        )
        copyAllItem.target = self
        copyAllItem.isEnabled = !(copyableMarkdown ?? loadedMarkdown ?? "").isEmpty
        menu.addItem(copyAllItem)

        menu.addItem(.separator())

        let selectAllItem = NSMenuItem(
            title: String(localized: "Select All"),
            action: #selector(selectAll(_:)),
            keyEquivalent: ""
        )
        selectAllItem.target = self
        menu.addItem(selectAllItem)

        return menu
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)):
            return controller.handle.map { winc_embed_status($0).has_selection } ?? false
        case #selector(copyAllMarkdown(_:)):
            return !(copyableMarkdown ?? loadedMarkdown ?? "").isEmpty
        case #selector(selectAll(_:)):
            return !(loadedMarkdown?.isEmpty ?? true)
        default:
            return false
        }
    }

    @objc func copy(_ sender: Any?) {
        guard let text = controller.copySelection(), !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func copyAllMarkdown(_ sender: Any?) {
        guard let markdown = copyableMarkdown ?? loadedMarkdown, !markdown.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
    }

    @objc override func selectAll(_ sender: Any?) {
        controller.selectAll()
        renderIfNeeded(force: true)
    }
}
