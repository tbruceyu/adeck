import AdeckHUD
import AppKit
import ImageIO
import SwiftUI

// MARK: - Lightbox Model & Pure Geometry Helpers

/// A single image item displayed inside the in-place conversation lightbox overlay.
struct ConversationImageLightboxItem: Identifiable, Equatable {
    let id: String
    let title: String
    let ordinal: Int?
    let attachment: ConversationImageAttachment?
    let fileURL: URL?
    let fallbackThumbnailURL: URL?
    let supportsAnnotate: Bool

    init(
        id: String,
        title: String,
        ordinal: Int? = nil,
        attachment: ConversationImageAttachment? = nil,
        fileURL: URL? = nil,
        fallbackThumbnailURL: URL? = nil,
        supportsAnnotate: Bool = true
    ) {
        self.id = id
        self.title = title
        self.ordinal = ordinal
        self.attachment = attachment
        self.fileURL = fileURL ?? attachment?.fileURL
        self.fallbackThumbnailURL = fallbackThumbnailURL
        self.supportsAnnotate = supportsAnnotate
    }

    static func fromFileURL(
        _ url: URL,
        id: String? = nil,
        title: String? = nil,
        ordinal: Int? = nil,
        supportsAnnotate: Bool = true
    ) -> Self {
        let standardized = url.standardizedFileURL
        return Self(
            id: id ?? standardized.path(percentEncoded: false),
            title: title ?? standardized.lastPathComponent,
            ordinal: ordinal,
            attachment: ConversationImageAttachment(ordinal: ordinal ?? 1, source: .file(standardized)),
            fileURL: standardized,
            fallbackThumbnailURL: nil,
            supportsAnnotate: supportsAnnotate
        )
    }

    /// Fast zero-I/O check for whether a local URL should preview inside the
    /// raster image lightbox (videos and editable SVGs stay on their dedicated tabs).
    static func isSupportedRasterImageURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty, ext != "svg", !FilePreviewKind.isVideoURL(url) else {
            return false
        }
        return FilePreviewSettings.imageExtensions.contains(ext)
    }
}

/// Active gallery state for the in-place image lightbox overlay.
struct ConversationImageLightboxState: Equatable {
    var items: [ConversationImageLightboxItem]
    var currentIndex: Int

    init?(items: [ConversationImageLightboxItem], currentIndex: Int = 0) {
        guard !items.isEmpty else { return nil }
        self.items = items
        self.currentIndex = min(max(currentIndex, 0), items.count - 1)
    }

    var currentItem: ConversationImageLightboxItem? {
        guard items.indices.contains(currentIndex) else { return nil }
        return items[currentIndex]
    }

    var canNavigatePrevious: Bool {
        currentIndex > 0
    }

    var canNavigateNext: Bool {
        currentIndex + 1 < items.count
    }

    mutating func step(by delta: Int) {
        guard !items.isEmpty else { return }
        currentIndex = min(max(currentIndex + delta, 0), items.count - 1)
    }

    mutating func select(index: Int) {
        guard items.indices.contains(index) else { return }
        currentIndex = index
    }
}

/// Pure, deterministic zoom and pan calculations for `ConversationImageLightboxOverlay`.
enum ConversationImageLightboxZoom {
    static let minScale: CGFloat = 0.5
    static let maxScale: CGFloat = 8.0
    static let fitScale: CGFloat = 1.0
    static let doubleClickZoomScale: CGFloat = 2.0
    static let zoomStepFactor: CGFloat = 1.25

    static func clampScale(_ scale: CGFloat) -> CGFloat {
        guard scale.isFinite else { return fitScale }
        return min(max(scale, minScale), maxScale)
    }

    static func zoomIn(from scale: CGFloat) -> CGFloat {
        clampScale(scale * zoomStepFactor)
    }

    static func zoomOut(from scale: CGFloat) -> CGFloat {
        clampScale(scale / zoomStepFactor)
    }

    static func toggledDoubleClickScale(from scale: CGFloat) -> CGFloat {
        abs(scale - fitScale) > 0.05 ? fitScale : doubleClickZoomScale
    }

    /// Computes the fitted logical display size for an image inside `containerSize`.
    /// Caps tiny images at 1:1 physical pixel dimensions so small icons never stretch
    /// blurry across the canvas while high-res screenshots fill the stage crisply.
    static func fittedSize(
        imagePixelSize: CGSize,
        in containerSize: CGSize
    ) -> CGSize {
        guard imagePixelSize.width > 0,
              imagePixelSize.height > 0,
              containerSize.width > 1,
              containerSize.height > 1 else {
            return .zero
        }
        let targetMaxW = min(containerSize.width, max(imagePixelSize.width, 1))
        let targetMaxH = min(containerSize.height, max(imagePixelSize.height, 1))
        let scale = min(targetMaxW / imagePixelSize.width, targetMaxH / imagePixelSize.height)
        return CGSize(
            width: max(1, (imagePixelSize.width * scale).rounded()),
            height: max(1, (imagePixelSize.height * scale).rounded())
        )
    }

    /// Clamps pan translation so the zoomed image stays anchored comfortably inside
    /// the stage and never drifts off-screen.
    static func clampedOffset(
        _ proposed: CGSize,
        fittedSize: CGSize,
        zoomScale: CGFloat,
        viewportSize: CGSize
    ) -> CGSize {
        guard zoomScale > 1.001,
              fittedSize.width > 0,
              fittedSize.height > 0,
              viewportSize.width > 0,
              viewportSize.height > 0 else {
            return .zero
        }
        let scaledW = fittedSize.width * zoomScale
        let scaledH = fittedSize.height * zoomScale
        let maxX = max(0, (scaledW - viewportSize.width) * 0.5 + 32)
        let maxY = max(0, (scaledH - viewportSize.height) * 0.5 + 32)
        return CGSize(
            width: min(max(proposed.width, -maxX), maxX),
            height: min(max(proposed.height, -maxY), maxY)
        )
    }
}

// MARK: - Async Full-Resolution Image Loader

private struct LoadedLightboxImage: @unchecked Sendable {
    let image: NSImage
    let originalPixelWidth: Int
    let originalPixelHeight: Int
    let fileByteSize: Int64?
}

private enum ConversationImageLightboxLoader {
    private static let maxDecodePixels = 4_096

    static func load(item: ConversationImageLightboxItem) async -> LoadedLightboxImage? {
        let attachment = item.attachment
        let fileURL = item.fileURL
        let task = Task.detached(priority: .userInitiated) { () -> LoadedLightboxImage? in
            guard !Task.isCancelled else { return nil }
            let source: ConversationImageAttachmentSource
            if let attachment {
                source = attachment.source
            } else if let fileURL {
                source = .file(fileURL)
            } else {
                return nil
            }
            return decodeImage(from: source)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func decodeImage(from source: ConversationImageAttachmentSource) -> LoadedLightboxImage? {
        guard !Task.isCancelled else { return nil }
        let imageSource: CGImageSource
        let byteSize: Int64?
        switch source {
        case .file(let rawURL):
            let url = rawURL.standardizedFileURL
            let path = url.path(percentEncoded: false)
            let attrs = try? FileManager.default.attributesOfItem(atPath: path)
            byteSize = (attrs?[.size] as? NSNumber)?.int64Value
            guard let src = CGImageSourceCreateWithURL(
                url as CFURL,
                [kCGImageSourceShouldCache: false] as CFDictionary
            ) else { return nil }
            imageSource = src

        case .embedded(let data, _, _):
            byteSize = Int64(data.count)
            guard let src = CGImageSourceCreateWithData(
                data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary
            ) else { return nil }
            imageSource = src
        }

        guard !Task.isCancelled, CGImageSourceGetCount(imageSource) > 0 else { return nil }

        let props = CGImageSourceCopyPropertiesAtIndex(
            imageSource,
            0,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ) as? [CFString: Any]
        var origW = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        var origH = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        if let orientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue,
           (5...8).contains(orientation) {
            swap(&origW, &origH)
        }

        let decodeOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDecodePixels,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard !Task.isCancelled,
              let cgImage = CGImageSourceCreateThumbnailAtIndex(
                  imageSource,
                  0,
                  decodeOptions as CFDictionary
              ) else {
            return nil
        }

        let width = origW > 0 ? origW : cgImage.width
        let height = origH > 0 ? origH : cgImage.height
        let nsImage = NSImage(
            cgImage: cgImage,
            size: NSSize(width: cgImage.width, height: cgImage.height)
        )
        return LoadedLightboxImage(
            image: nsImage,
            originalPixelWidth: width,
            originalPixelHeight: height,
            fileByteSize: byteSize
        )
    }
}

// MARK: - In-Place Lightbox Overlay View

/// Sleek, zero-page-jump frosted-glass image lightbox overlay scoped to the
/// active conversation/composer surface. Supports `Esc` / `Space` / backdrop click
/// dismissal, `←`/`→` gallery browsing + filmstrip, double-click / pinch / `+`/`-`/`0`
/// zoom & drag-to-pan, `⌘C` image copy, right-click actions, annotation handoff,
/// and 1-click escalation to a full tab.
struct ConversationImageLightboxOverlay: View {
    @Binding var state: ConversationImageLightboxState?
    var isActive: Bool = true
    var onOpenInTab: ((ConversationImageLightboxItem) -> Void)? = nil
    var onAnnotate: ((ConversationImageLightboxItem, NSImage) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme

    @State private var loadedImage: LoadedLightboxImage?
    @State private var placeholderImage: NSImage?
    @State private var isLoading = false
    @State private var loadFailed = false
    @State private var zoomScale: CGFloat = ConversationImageLightboxZoom.fitScale
    @State private var panOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize? = nil
    @State private var pinchBaseScale: CGFloat? = nil
    @State private var copiedFeedback = false
    @State private var copiedResetTask: Task<Void, Never>? = nil
    @State private var filmstripThumbnails: [String: NSImage] = [:]

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        if let activeState = state, let item = activeState.currentItem {
            lightboxContent(state: activeState, item: item)
                .transition(.opacity)
                .zIndex(900)
        }
    }

    @ViewBuilder
    private func lightboxContent(
        state activeState: ConversationImageLightboxState,
        item: ConversationImageLightboxItem
    ) -> some View {
        let displayImage = loadedImage?.image ?? placeholderImage
        let showGalleryChrome = activeState.items.count > 1

        GeometryReader { geo in
            let topHudClearance: CGFloat = 68
            let bottomClearance: CGFloat = showGalleryChrome ? 86 : 36
            let sideClearance: CGFloat = showGalleryChrome ? 76 : 36
            let stageSize = CGSize(
                width: max(120, geo.size.width - sideClearance * 2),
                height: max(120, geo.size.height - topHudClearance - bottomClearance)
            )

            ZStack {
                // 1. Frosted adaptive scrim backdrop — keeps the underlying conversation
                // softly recognizable for visual continuity; clicking anywhere dismisses.
                backdropLayer
                    .onTapGesture {
                        dismiss()
                    }

                // 2. Centered interactive image stage
                VStack(spacing: 0) {
                    Spacer().frame(height: topHudClearance)

                    ZStack {
                        if let displayImage {
                            let pixelSize: CGSize = {
                                if let loadedImage {
                                    return CGSize(
                                        width: CGFloat(loadedImage.originalPixelWidth),
                                        height: CGFloat(loadedImage.originalPixelHeight)
                                    )
                                }
                                return displayImage.size
                            }()
                            let fitted = ConversationImageLightboxZoom.fittedSize(
                                imagePixelSize: pixelSize,
                                in: stageSize
                            )
                            let effectiveFitted = (fitted.width > 1 && fitted.height > 1)
                                ? fitted
                                : CGSize(width: min(stageSize.width, 320), height: min(stageSize.height, 240))

                            imageFrameView(
                                image: displayImage,
                                fittedSize: effectiveFitted,
                                viewportSize: geo.size,
                                item: item
                            )
                            .scaleEffect(zoomScale)
                            .offset(panOffset)
                            .gesture(panGesture(fittedSize: effectiveFitted, viewportSize: geo.size))
                            .simultaneousGesture(magnificationGesture(fittedSize: effectiveFitted, viewportSize: geo.size))
                            .onTapGesture(count: 2) {
                                toggleDoubleClickZoom(fittedSize: effectiveFitted, viewportSize: geo.size)
                            }
                            .contextMenu {
                                imageContextMenu(item: item, image: displayImage)
                            }
                        } else if loadFailed {
                            errorCard(for: item)
                        } else {
                            ProgressView()
                                .controlSize(.regular)
                                .tint(AdeckHighlight.accent)
                                .padding(20)
                                .background(hudGlassSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }
                    .frame(width: stageSize.width, height: stageSize.height)

                    Spacer().frame(height: bottomClearance)
                }

                // 3. Floating Left / Right gallery arrows when multiple images exist
                if showGalleryChrome {
                    HStack {
                        galleryNavButton(
                            systemImage: "chevron.left",
                            enabled: activeState.canNavigatePrevious,
                            tooltip: ShortcutTooltipFormatter.tooltip(
                                String(localized: "Previous Image"),
                                shortcut: "←"
                            ),
                            accessibilityLabel: String(localized: "Previous Image")
                        ) {
                            navigate(by: -1)
                        }

                        Spacer()

                        galleryNavButton(
                            systemImage: "chevron.right",
                            enabled: activeState.canNavigateNext,
                            tooltip: ShortcutTooltipFormatter.tooltip(
                                String(localized: "Next Image"),
                                shortcut: "→"
                            ),
                            accessibilityLabel: String(localized: "Next Image")
                        ) {
                            navigate(by: 1)
                        }
                    }
                    .padding(.horizontal, 18)
                }

                // 4. Floating Top Glass HUD Bar
                VStack {
                    topHudBar(state: activeState, item: item, image: displayImage)
                        .padding(.horizontal, 16)
                        .padding(.top, 14)
                    Spacer()
                }

                // 5. Floating Bottom Glass Filmstrip (multi-image turns / composer strips)
                if showGalleryChrome {
                    VStack {
                        Spacer()
                        bottomFilmstrip(state: activeState)
                            .padding(.horizontal, 20)
                            .padding(.bottom, 16)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .background {
                ConversationImageLightboxKeyBridge(
                    isActive: isActive,
                    canNavigate: activeState.items.count > 1,
                    onDismiss: { dismiss() },
                    onNavigate: { delta in navigate(by: delta) },
                    onZoomIn: { applyZoom(ConversationImageLightboxZoom.zoomIn(from: zoomScale)) },
                    onZoomOut: { applyZoom(ConversationImageLightboxZoom.zoomOut(from: zoomScale)) },
                    onResetZoom: {
                        applyZoom(ConversationImageLightboxZoom.toggledDoubleClickScale(from: zoomScale))
                    },
                    onCopyImage: { copyCurrentImage() }
                )
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation-image-lightbox-overlay")
        .task(id: item.id) {
            await loadActiveItem(item)
        }
        .task(id: activeState.items.map(\.id).joined(separator: "|")) {
            await loadFilmstripThumbnails(for: activeState.items)
        }
        .onDisappear {
            copiedResetTask?.cancel()
            copiedResetTask = nil
            loadedImage = nil
            placeholderImage = nil
            filmstripThumbnails.removeAll()
        }
    }

    // MARK: - Backdrop & Glass Surfaces

    private var backdropLayer: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .opacity(isDark ? 0.68 : 0.72)
            Rectangle()
                .fill(
                    isDark
                        ? Color.black.opacity(0.64)
                        : Color(nsColor: NSColor(srgbRed: 0.08, green: 0.10, blue: 0.14, alpha: 0.44))
                )
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
    }

    private var hudFill: Color {
        isDark
            ? Color(nsColor: NSColor(srgbRed: 0.11, green: 0.125, blue: 0.15, alpha: 0.84))
            : Color(nsColor: NSColor(srgbRed: 0.98, green: 0.985, blue: 0.992, alpha: 0.90))
    }

    private var hudBorder: Color {
        isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.10)
    }

    private var hudPrimaryInk: Color {
        isDark ? Color.white.opacity(0.94) : Color(white: 0.10)
    }

    private var hudSecondaryInk: Color {
        isDark ? Color.white.opacity(0.62) : Color(white: 0.40)
    }

    private var hudDivider: Color {
        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)
    }

    private var hudGlassSurface: some ShapeStyle {
        hudFill
    }

    // MARK: - Top Floating HUD Bar

    private func topHudBar(
        state activeState: ConversationImageLightboxState,
        item: ConversationImageLightboxItem,
        image: NSImage?
    ) -> some View {
        HStack(spacing: 10) {
            // Left: counter pill + filename + pixel/size metadata
            HStack(spacing: 8) {
                if activeState.items.count > 1 {
                    Text("\(activeState.currentIndex + 1) / \(activeState.items.count)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule()
                                .fill(AdeckHighlight.softFill(for: colorScheme))
                        )
                        .overlay(
                            Capsule()
                                .stroke(AdeckHighlight.softBorder(for: colorScheme), lineWidth: 0.75)
                        )
                }

                Text(item.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(hudPrimaryInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.fileURL?.path(percentEncoded: false) ?? item.title)

                if let meta = metadataBadgeText {
                    Text(meta)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(hudSecondaryInk)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            // Right: zoom controls + image actions + close
            HStack(spacing: 4) {
                if copiedFeedback {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                        Text(String(localized: "Copied"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(Color.green)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.green.opacity(isDark ? 0.16 : 0.12), in: Capsule())
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }

                LightboxHudIconButton(
                    systemImage: "minus",
                    isDark: isDark,
                    disabled: zoomScale <= ConversationImageLightboxZoom.minScale + 0.01,
                    tooltip: ShortcutTooltipFormatter.tooltip(String(localized: "Zoom Out"), shortcut: "-"),
                    accessibilityLabel: String(localized: "Zoom Out")
                ) {
                    applyZoom(ConversationImageLightboxZoom.zoomOut(from: zoomScale))
                }

                Button {
                    applyZoom(ConversationImageLightboxZoom.toggledDoubleClickScale(from: zoomScale))
                } label: {
                    Text("\(Int((zoomScale * 100).rounded()))%")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(
                            abs(zoomScale - 1.0) > 0.02
                                ? AdeckHighlight.foreground(for: colorScheme)
                                : hudSecondaryInk
                        )
                        .frame(minWidth: 42, minHeight: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(
                    abs(zoomScale - 1.0) > 0.02
                        ? ShortcutTooltipFormatter.tooltip(String(localized: "Reset Zoom"), shortcut: "0")
                        : ShortcutTooltipFormatter.tooltip(String(localized: "Actual Size"), shortcut: "0")
                )

                LightboxHudIconButton(
                    systemImage: "plus",
                    isDark: isDark,
                    disabled: zoomScale >= ConversationImageLightboxZoom.maxScale - 0.01,
                    tooltip: ShortcutTooltipFormatter.tooltip(String(localized: "Zoom In"), shortcut: "+"),
                    accessibilityLabel: String(localized: "Zoom In")
                ) {
                    applyZoom(ConversationImageLightboxZoom.zoomIn(from: zoomScale))
                }

                Rectangle()
                    .fill(hudDivider)
                    .frame(width: 1, height: 14)
                    .padding(.horizontal, 4)

                LightboxHudIconButton(
                    systemImage: copiedFeedback ? "checkmark" : "doc.on.doc",
                    isDark: isDark,
                    tint: copiedFeedback ? .green : nil,
                    disabled: image == nil,
                    tooltip: ShortcutTooltipFormatter.tooltip(String(localized: "Copy Image"), shortcut: "⌘C"),
                    accessibilityLabel: String(localized: "Copy Image")
                ) {
                    copyCurrentImage()
                }

                if item.supportsAnnotate, let onAnnotate, let image {
                    LightboxHudIconButton(
                        systemImage: "mappin.and.ellipse",
                        isDark: isDark,
                        tooltip: String(localized: "Annotate Image…"),
                        accessibilityLabel: String(localized: "Annotate Image…")
                    ) {
                        let targetItem = item
                        let targetImage = image
                        dismiss()
                        onAnnotate(targetItem, targetImage)
                    }
                }

                if let onOpenInTab {
                    LightboxHudIconButton(
                        systemImage: "arrow.up.right.square",
                        isDark: isDark,
                        tooltip: String(localized: "Open in New Tab"),
                        accessibilityLabel: String(localized: "Open in New Tab")
                    ) {
                        let targetItem = item
                        dismiss()
                        onOpenInTab(targetItem)
                    }
                }

                if let fileURL = item.fileURL {
                    LightboxHudIconButton(
                        systemImage: "folder",
                        isDark: isDark,
                        tooltip: String(localized: "Reveal in Finder"),
                        accessibilityLabel: String(localized: "Reveal in Finder")
                    ) {
                        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                    }
                }

                Rectangle()
                    .fill(hudDivider)
                    .frame(width: 1, height: 14)
                    .padding(.horizontal, 4)

                LightboxHudIconButton(
                    systemImage: "xmark",
                    isDark: isDark,
                    tooltip: ShortcutTooltipFormatter.tooltip(String(localized: "Close"), shortcut: "Esc"),
                    accessibilityLabel: String(localized: "Close")
                ) {
                    dismiss()
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: 960)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(hudFill)
                )
        }
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(hudBorder, lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(isDark ? 0.38 : 0.16), radius: 16, y: 6)
        .animation(.easeOut(duration: 0.15), value: copiedFeedback)
    }

    private var metadataBadgeText: String? {
        guard let loadedImage else { return nil }
        var parts = ["\(loadedImage.originalPixelWidth) × \(loadedImage.originalPixelHeight)"]
        if let bytes = loadedImage.fileByteSize, bytes > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Image Frame & Error State

    private func imageFrameView(
        image: NSImage,
        fittedSize: CGSize,
        viewportSize: CGSize,
        item: ConversationImageLightboxItem
    ) -> some View {
        let cornerRadius: CGFloat = zoomScale > 1.01 ? 2 : 10
        return Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: fittedSize.width, height: fittedSize.height)
            .background(
                // Subtle matte backing keeps transparent PNGs cleanly legible in both themes.
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(isDark ? Color(white: 0.12) : Color(white: 0.96))
            )
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(
                        Color.white.opacity(isDark ? 0.14 : 0.36),
                        lineWidth: 0.75
                    )
            )
            .shadow(
                color: Color.black.opacity(isDark ? 0.52 : 0.26),
                radius: 28,
                y: 12
            )
            .contentShape(Rectangle())
    }

    private func errorCard(for item: ConversationImageLightboxItem) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(hudSecondaryInk)
            Text(String(localized: "Unable to load image"))
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(hudPrimaryInk)
            Text(item.title)
                .font(.system(size: 11.5))
                .foregroundStyle(hudSecondaryInk)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            HStack(spacing: 8) {
                if let fileURL = item.fileURL {
                    Button(String(localized: "Reveal in Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Button(String(localized: "Close")) {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(AdeckHighlight.solidFill)
                .controlSize(.small)
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(hudFill)
                )
        }
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(hudBorder, lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(isDark ? 0.42 : 0.18), radius: 20, y: 8)
    }

    // MARK: - Gallery Navigation & Bottom Filmstrip

    private func galleryNavButton(
        systemImage: String,
        enabled: Bool,
        tooltip: String,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        LightboxNavCircleButton(
            systemImage: systemImage,
            isDark: isDark,
            enabled: enabled,
            hudFill: hudFill,
            hudBorder: hudBorder,
            hudPrimaryInk: hudPrimaryInk,
            tooltip: tooltip,
            accessibilityLabel: accessibilityLabel,
            action: action
        )
    }

    private func bottomFilmstrip(state activeState: ConversationImageLightboxState) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(Array(activeState.items.enumerated()), id: \.element.id) { index, thumbItem in
                    let isSelected = index == activeState.currentIndex
                    Button {
                        selectImage(at: index)
                    } label: {
                        ZStack(alignment: .bottomTrailing) {
                            if let thumb = filmstripThumbnails[thumbItem.id] {
                                Image(nsImage: thumb)
                                    .resizable()
                                    .interpolation(.high)
                                    .scaledToFill()
                                    .frame(width: 52, height: 38)
                                    .clipped()
                            } else {
                                Rectangle()
                                    .fill(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06))
                                    .frame(width: 52, height: 38)
                                    .overlay {
                                        Image(systemName: "photo")
                                            .font(.system(size: 11))
                                            .foregroundStyle(hudSecondaryInk)
                                    }
                            }

                            if let ordinal = thumbItem.ordinal {
                                Text("#\(ordinal)")
                                    .font(.system(size: 8.5, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Color.black.opacity(0.68), in: Capsule())
                                    .padding(3)
                            }
                        }
                        .frame(width: 52, height: 38)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(
                                    isSelected
                                        ? AdeckHighlight.accent
                                        : (isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.14)),
                                    lineWidth: isSelected ? 2 : 0.75
                                )
                        )
                        .opacity(isSelected ? 1.0 : 0.68)
                        .scaleEffect(isSelected ? 1.05 : 1.0)
                        .animation(.easeOut(duration: 0.14), value: isSelected)
                    }
                    .buttonStyle(.plain)
                    .help(thumbItem.title)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        }
        .fixedSize(horizontal: activeState.items.count <= 8, vertical: true)
        .frame(maxWidth: 560)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(hudFill)
                )
        }
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(hudBorder, lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(isDark ? 0.36 : 0.15), radius: 14, y: 6)
    }

    // MARK: - Right-Click Context Menu

    @ViewBuilder
    private func imageContextMenu(
        item: ConversationImageLightboxItem,
        image: NSImage
    ) -> some View {
        Button {
            copyCurrentImage()
        } label: {
            Label(String(localized: "Copy Image"), systemImage: "doc.on.doc")
        }

        Divider()

        Button {
            applyZoom(ConversationImageLightboxZoom.zoomIn(from: zoomScale))
        } label: {
            Label(String(localized: "Zoom In"), systemImage: "plus.magnifyingglass")
        }
        .disabled(zoomScale >= ConversationImageLightboxZoom.maxScale - 0.01)

        Button {
            applyZoom(ConversationImageLightboxZoom.zoomOut(from: zoomScale))
        } label: {
            Label(String(localized: "Zoom Out"), systemImage: "minus.magnifyingglass")
        }
        .disabled(zoomScale <= ConversationImageLightboxZoom.minScale + 0.01)

        Button {
            applyZoom(ConversationImageLightboxZoom.fitScale)
        } label: {
            Label(String(localized: "Reset Zoom"), systemImage: "arrow.up.left.and.arrow.down.right")
        }
        .disabled(abs(zoomScale - ConversationImageLightboxZoom.fitScale) < 0.02)

        Divider()

        if item.supportsAnnotate, let onAnnotate {
            Button {
                let targetItem = item
                let targetImage = image
                dismiss()
                onAnnotate(targetItem, targetImage)
            } label: {
                Label(String(localized: "Annotate Image…"), systemImage: "mappin.and.ellipse")
            }
        }

        if let onOpenInTab {
            Button {
                let targetItem = item
                dismiss()
                onOpenInTab(targetItem)
            } label: {
                Label(String(localized: "Open in New Tab"), systemImage: "arrow.up.right.square")
            }
        }

        if let fileURL = item.fileURL {
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            } label: {
                Label(String(localized: "Reveal in Finder"), systemImage: "folder")
            }

            Button {
                AgentSessionClipboard.copy(fileURL.path(percentEncoded: false))
            } label: {
                Label(String(localized: "Copy Path"), systemImage: "link")
            }
        }

        Divider()

        Button {
            dismiss()
        } label: {
            Label(String(localized: "Close"), systemImage: "xmark")
        }
    }

    // MARK: - Gestures & Interactions

    private func panGesture(fittedSize: CGSize, viewportSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                guard zoomScale > 1.001 else { return }
                if dragStartOffset == nil {
                    dragStartOffset = panOffset
                }
                let base = dragStartOffset ?? .zero
                let proposed = CGSize(
                    width: base.width + value.translation.width,
                    height: base.height + value.translation.height
                )
                panOffset = ConversationImageLightboxZoom.clampedOffset(
                    proposed,
                    fittedSize: fittedSize,
                    zoomScale: zoomScale,
                    viewportSize: viewportSize
                )
            }
            .onEnded { _ in
                dragStartOffset = nil
            }
    }

    private func magnificationGesture(fittedSize: CGSize, viewportSize: CGSize) -> some Gesture {
        MagnificationGesture()
            .onChanged { value in
                if pinchBaseScale == nil {
                    pinchBaseScale = zoomScale
                }
                let nextScale = ConversationImageLightboxZoom.clampScale((pinchBaseScale ?? 1.0) * value)
                zoomScale = nextScale
                panOffset = ConversationImageLightboxZoom.clampedOffset(
                    panOffset,
                    fittedSize: fittedSize,
                    zoomScale: nextScale,
                    viewportSize: viewportSize
                )
            }
            .onEnded { _ in
                pinchBaseScale = nil
                if zoomScale < 1.04 && zoomScale > 0.96 {
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
                        zoomScale = ConversationImageLightboxZoom.fitScale
                        panOffset = .zero
                    }
                }
            }
    }

    private func toggleDoubleClickZoom(fittedSize: CGSize, viewportSize: CGSize) {
        let next = ConversationImageLightboxZoom.toggledDoubleClickScale(from: zoomScale)
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            zoomScale = next
            panOffset = ConversationImageLightboxZoom.clampedOffset(
                next <= 1.001 ? .zero : panOffset,
                fittedSize: fittedSize,
                zoomScale: next,
                viewportSize: viewportSize
            )
        }
    }

    private func applyZoom(_ newScale: CGFloat) {
        let clamped = ConversationImageLightboxZoom.clampScale(newScale)
        withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
            zoomScale = clamped
            if clamped <= 1.001 {
                panOffset = .zero
            }
        }
    }

    private func navigate(by delta: Int) {
        guard var current = state else { return }
        let previous = current.currentIndex
        current.step(by: delta)
        guard current.currentIndex != previous else { return }
        resetZoomAndPan()
        state = current
    }

    private func selectImage(at index: Int) {
        guard var current = state, current.currentIndex != index else { return }
        current.select(index: index)
        resetZoomAndPan()
        state = current
    }

    private func resetZoomAndPan() {
        zoomScale = ConversationImageLightboxZoom.fitScale
        panOffset = .zero
        dragStartOffset = nil
        pinchBaseScale = nil
    }

    private func dismiss() {
        withAnimation(.easeOut(duration: 0.15)) {
            state = nil
        }
    }

    private func copyCurrentImage() {
        let activeItem = state?.currentItem
        let fallbackImage = loadedImage?.image ?? placeholderImage
        guard activeItem != nil || fallbackImage != nil else { return }

        if let attachment = activeItem?.attachment, !attachment.isVideo {
            Task {
                let ok = await AdeckImageClipboard.copyAttachment(attachment)
                if ok {
                    showCopiedFeedback()
                } else if let fallbackImage, AdeckImageClipboard.copyImage(fallbackImage) {
                    showCopiedFeedback()
                }
            }
            return
        }

        if let fileURL = activeItem?.fileURL, AdeckImageClipboard.copyImage(at: fileURL) {
            showCopiedFeedback()
            return
        }

        if let fallbackImage, AdeckImageClipboard.copyImage(fallbackImage) {
            showCopiedFeedback()
        }
    }

    private func showCopiedFeedback() {
        copiedFeedback = true
        copiedResetTask?.cancel()
        copiedResetTask = Task {
            try? await Task.sleep(for: .milliseconds(1350))
            guard !Task.isCancelled else { return }
            copiedFeedback = false
        }
    }

    // MARK: - Async Image Loading

    private func loadActiveItem(_ item: ConversationImageLightboxItem) async {
        resetZoomAndPan()
        loadFailed = false
        isLoading = true

        // Immediately surface any already-loaded filmstrip or materialized thumbnail
        // so switching images has zero black flash while full resolution decodes.
        if let thumb = filmstripThumbnails[item.id] {
            placeholderImage = thumb
        } else if let fallbackURL = item.fallbackThumbnailURL,
                  let thumb = await AgentPromptImageThumbnailLoader.thumbnail(for: fallbackURL, maxPixelSize: 256) {
            placeholderImage = thumb.image
        } else {
            placeholderImage = nil
        }
        loadedImage = nil

        let decoded = await ConversationImageLightboxLoader.load(item: item)
        guard !Task.isCancelled else { return }
        isLoading = false
        if let decoded {
            loadedImage = decoded
            placeholderImage = nil
        } else if let fallback = placeholderImage {
            loadedImage = LoadedLightboxImage(
                image: fallback,
                originalPixelWidth: Int(fallback.size.width),
                originalPixelHeight: Int(fallback.size.height),
                fileByteSize: nil
            )
            placeholderImage = nil
        } else {
            loadFailed = true
        }
    }

    private func loadFilmstripThumbnails(for items: [ConversationImageLightboxItem]) async {
        guard items.count > 1 else {
            filmstripThumbnails.removeAll()
            return
        }
        let validIDs = Set(items.map(\.id))
        filmstripThumbnails = filmstripThumbnails.filter { validIDs.contains($0.key) }

        for item in items {
            guard !Task.isCancelled else { return }
            if filmstripThumbnails[item.id] != nil { continue }
            let loaded: AgentPromptImageThumbnail?
            if let attachment = item.attachment {
                loaded = await AgentPromptImageThumbnailLoader.thumbnail(for: attachment, maxPixelSize: 160)
            } else if let fileURL = item.fileURL {
                loaded = await AgentPromptImageThumbnailLoader.thumbnail(for: fileURL, maxPixelSize: 160)
            } else {
                loaded = nil
            }
            guard !Task.isCancelled else { return }
            if let loaded {
                filmstripThumbnails[item.id] = loaded.image
            }
        }
    }
}

// MARK: - Hover-Aware Lightbox Controls

private struct LightboxHudIconButton: View {
    let systemImage: String
    let isDark: Bool
    var tint: Color? = nil
    var disabled: Bool = false
    let tooltip: String
    let accessibilityLabel: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(
                    tint
                        ?? (isDark
                            ? Color.white.opacity(disabled ? 0.28 : (isHovered ? 1.0 : 0.80))
                            : Color.black.opacity(disabled ? 0.26 : (isHovered ? 0.95 : 0.72)))
                )
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(
                            isHovered && !disabled
                                ? (isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.08))
                                : Color.clear
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { isHovered = $0 }
        .help(tooltip)
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct LightboxNavCircleButton: View {
    let systemImage: String
    let isDark: Bool
    let enabled: Bool
    let hudFill: Color
    let hudBorder: Color
    let hudPrimaryInk: Color
    let tooltip: String
    let accessibilityLabel: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(hudPrimaryInk.opacity(enabled ? (isHovered ? 1.0 : 0.86) : 0.28))
                .frame(width: 38, height: 38)
                .background {
                    Circle()
                        .fill(.regularMaterial)
                        .overlay(
                            Circle()
                                .fill(hudFill)
                        )
                        .overlay(
                            Circle()
                                .fill(
                                    isHovered && enabled
                                        ? (isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.06))
                                        : Color.clear
                                )
                        )
                }
                .overlay(
                    Circle()
                        .stroke(hudBorder, lineWidth: 0.75)
                )
                .shadow(color: Color.black.opacity(isDark ? 0.34 : 0.16), radius: 10, y: 4)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1.0 : 0.45)
        .onHover { isHovered = $0 }
        .help(tooltip)
        .accessibilityLabel(accessibilityLabel)
    }
}

// MARK: - Scoped AppKit Keyboard & Focus Bridge

/// Captures keyboard focus while the lightbox overlay is visible, intercepts
/// `Esc`, `Space`, `←`/`→`, `+`/`-`/`0`, and `⌘C` strictly for the owning key
/// window without leaking to hidden terminals/composers, and restores the prior
/// first responder cleanly on dismissal.
private struct ConversationImageLightboxKeyBridge: NSViewRepresentable {
    let isActive: Bool
    let canNavigate: Bool
    let onDismiss: () -> Void
    let onNavigate: (Int) -> Void
    let onZoomIn: () -> Void
    let onZoomOut: () -> Void
    let onResetZoom: () -> Void
    let onCopyImage: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> BridgeNSView {
        let view = BridgeNSView()
        updateCoordinator(context.coordinator)
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: BridgeNSView, context: Context) {
        updateCoordinator(context.coordinator)
    }

    static func dismantleNSView(_ nsView: BridgeNSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    private func updateCoordinator(_ coordinator: Coordinator) {
        coordinator.isActive = isActive
        coordinator.canNavigate = canNavigate
        coordinator.onDismiss = onDismiss
        coordinator.onNavigate = onNavigate
        coordinator.onZoomIn = onZoomIn
        coordinator.onZoomOut = onZoomOut
        coordinator.onResetZoom = onResetZoom
        coordinator.onCopyImage = onCopyImage
    }

    final class BridgeNSView: NSView {
        var onWindowChanged: ((NSWindow?) -> Void)?

        override var acceptsFirstResponder: Bool { true }

        // Never intercept pointer events meant for the SwiftUI overlay above.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChanged?(window)
        }
    }

    @MainActor
    final class Coordinator {
        weak var bridgeView: BridgeNSView?
        private weak var previousFirstResponder: NSResponder?
        private weak var capturedWindow: NSWindow?
        private nonisolated(unsafe) var keyMonitor: Any?

        var isActive = true
        var canNavigate = false
        var onDismiss: () -> Void = {}
        var onNavigate: (Int) -> Void = { _ in }
        var onZoomIn: () -> Void = {}
        var onZoomOut: () -> Void = {}
        var onResetZoom: () -> Void = {}
        var onCopyImage: () -> Void = {}

        func attach(to view: BridgeNSView) {
            bridgeView = view
            view.onWindowChanged = { [weak self] window in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let window {
                        self.activate(in: window, view: view)
                    } else {
                        self.removeMonitor()
                    }
                }
            }
            if let window = view.window {
                activate(in: window, view: view)
            }
        }

        private func activate(in window: NSWindow, view: BridgeNSView) {
            installMonitorIfNeeded()
            guard capturedWindow == nil else { return }
            capturedWindow = window
            previousFirstResponder = window.firstResponder
            DispatchQueue.main.async { [weak window, weak view] in
                guard let window, let view, view.window === window,
                      !view.isHiddenOrHasHiddenAncestor else { return }
                window.makeFirstResponder(view)
            }
        }

        func detach() {
            bridgeView?.onWindowChanged = nil
            removeMonitor()
            restoreFocusIfPossible()
            bridgeView = nil
            capturedWindow = nil
            previousFirstResponder = nil
        }

        deinit {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
            }
        }

        private func restoreFocusIfPossible() {
            guard let window = capturedWindow,
                  let prior = previousFirstResponder,
                  prior !== bridgeView else { return }
            if let priorView = prior as? NSView {
                guard priorView.window === window, !priorView.isHiddenOrHasHiddenAncestor else {
                    return
                }
            }
            DispatchQueue.main.async { [weak window, weak prior] in
                guard let window, let prior else { return }
                if let priorView = prior as? NSView,
                   priorView.window !== window || priorView.isHiddenOrHasHiddenAncestor {
                    return
                }
                window.makeFirstResponder(prior)
            }
        }

        private func installMonitorIfNeeded() {
            guard keyMonitor == nil else { return }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return self.handleKeyDown(event)
            }
        }

        private func removeMonitor() {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
                self.keyMonitor = nil
            }
        }

        private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
            guard isActive,
                  let view = bridgeView,
                  !view.isHiddenOrHasHiddenAncestor,
                  let window = view.window,
                  window.isKeyWindow,
                  event.window === window else {
                return event
            }

            let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

            // Esc or Space dismisses the lightbox cleanly.
            if (event.keyCode == 53 || event.keyCode == 49), mods.isEmpty {
                onDismiss()
                return nil
            }

            // Left / Right arrows step through the image gallery.
            if mods.isEmpty, canNavigate {
                if event.keyCode == 123 { // Left arrow
                    onNavigate(-1)
                    return nil
                }
                if event.keyCode == 124 { // Right arrow
                    onNavigate(1)
                    return nil
                }
            }

            // Cmd+C copies the currently previewed image (keyCode 8 fallback for non-Latin layouts).
            if mods == [.command], (key == "c" || event.keyCode == 8) {
                onCopyImage()
                return nil
            }

            // Zoom shortcuts: +, =, Cmd+=, Cmd++ / -, Cmd+- / 0, Cmd+0.
            let isZoomMods = mods.isEmpty || mods == [.command] || mods == [.shift] || mods == [.command, .shift]
            if isZoomMods {
                if key == "+" || key == "=" || event.keyCode == 69 {
                    onZoomIn()
                    return nil
                }
                if key == "-" || event.keyCode == 78 {
                    onZoomOut()
                    return nil
                }
                if key == "0" || event.keyCode == 82 {
                    onResetZoom()
                    return nil
                }
            }

            return event
        }
    }
}
