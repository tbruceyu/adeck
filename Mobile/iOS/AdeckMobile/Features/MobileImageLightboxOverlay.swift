import Nuke
import SwiftUI
import UIKit

// MARK: - iOS Lightbox Model & Pure Geometry

struct MobileImageLightboxItem: Identifiable, Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case local(UIImage)
        case remote(deviceID: String, path: String)
        case network(URL)

        static func == (lhs: Source, rhs: Source) -> Bool {
            switch (lhs, rhs) {
            case (.local(let a), .local(let b)):
                return a === b
            case (.remote(let ld, let lp), .remote(let rd, let rp)):
                return ld == rd && lp == rp
            case (.network(let lu), .network(let ru)):
                return lu == ru
            default:
                return false
            }
        }
    }

    let id: String
    let title: String
    let ordinal: Int?
    let source: Source
    let supportsAnnotate: Bool

    init(
        id: String,
        title: String,
        ordinal: Int? = nil,
        source: Source,
        supportsAnnotate: Bool = false
    ) {
        self.id = id
        self.title = title
        self.ordinal = ordinal
        self.source = source
        self.supportsAnnotate = supportsAnnotate
    }

    static func local(
        _ image: UIImage,
        id: String,
        title: String,
        ordinal: Int? = nil,
        supportsAnnotate: Bool = true
    ) -> Self {
        Self(
            id: id,
            title: title,
            ordinal: ordinal,
            source: .local(image),
            supportsAnnotate: supportsAnnotate
        )
    }

    static func remote(
        deviceID: String,
        path: String,
        title: String? = nil,
        ordinal: Int? = nil
    ) -> Self {
        let filename = URL(fileURLWithPath: path).lastPathComponent
        return Self(
            id: "\(deviceID)::\(path)",
            title: title ?? (filename.isEmpty ? path : filename),
            ordinal: ordinal,
            source: .remote(deviceID: deviceID, path: path),
            supportsAnnotate: false
        )
    }

    static func network(
        _ url: URL,
        title: String? = nil,
        ordinal: Int? = nil
    ) -> Self {
        let filename = url.lastPathComponent
        return Self(
            id: "network::\(url.absoluteString)",
            title: title ?? (filename.isEmpty ? url.absoluteString : filename),
            ordinal: ordinal,
            source: .network(url),
            supportsAnnotate: false
        )
    }

    var remotePath: String? {
        if case .remote(_, let path) = source {
            return path
        }
        return nil
    }

    var networkURL: URL? {
        if case .network(let url) = source {
            return url
        }
        return nil
    }

    var localPreviewImage: UIImage? {
        if case .local(let image) = source {
            return image
        }
        return nil
    }
}

struct MobileImageLightboxState: Equatable, Sendable {
    var items: [MobileImageLightboxItem]
    var currentIndex: Int

    init?(items: [MobileImageLightboxItem], currentIndex: Int = 0) {
        guard !items.isEmpty else { return nil }
        self.items = items
        self.currentIndex = min(max(currentIndex, 0), items.count - 1)
    }

    var currentItem: MobileImageLightboxItem? {
        guard items.indices.contains(currentIndex) else { return nil }
        return items[currentIndex]
    }

    var canNavigatePrevious: Bool { currentIndex > 0 }
    var canNavigateNext: Bool { currentIndex + 1 < items.count }

    mutating func step(by delta: Int) {
        guard !items.isEmpty else { return }
        currentIndex = min(max(currentIndex + delta, 0), items.count - 1)
    }

    mutating func select(index: Int) {
        guard items.indices.contains(index) else { return }
        currentIndex = index
    }

    /// True when `path` refers to a raster image suitable for the in-place lightbox
    /// (videos, audio, SVGs, PDFs, and source files continue to use `RemoteFileViewerView`).
    static func isSupportedRasterImagePath(_ path: String) -> Bool {
        let filename = URL(fileURLWithPath: path).lastPathComponent
        guard !filename.isEmpty else { return false }
        return RemoteFileKind.classify(name: filename, isDir: false, mimeType: nil) == .image
    }
}

enum MobileImageLightboxZoom {
    static let minScale: CGFloat = 1.0
    static let maxScale: CGFloat = 6.0
    static let doubleTapScale: CGFloat = 2.5
    static let dismissDistanceThreshold: CGFloat = 110

    static func clampScale(_ scale: CGFloat) -> CGFloat {
        guard scale.isFinite else { return minScale }
        return min(max(scale, minScale), maxScale)
    }

    static func toggledDoubleTapScale(from scale: CGFloat) -> CGFloat {
        scale > 1.05 ? minScale : doubleTapScale
    }

    static func clampedOffset(
        _ proposed: CGSize,
        stageSize: CGSize,
        zoomScale: CGFloat
    ) -> CGSize {
        guard zoomScale > 1.01, stageSize.width > 0, stageSize.height > 0 else {
            return .zero
        }
        let maxX = max(0, (stageSize.width * (zoomScale - 1.0)) * 0.5 + 24)
        let maxY = max(0, (stageSize.height * (zoomScale - 1.0)) * 0.5 + 24)
        return CGSize(
            width: min(max(proposed.width, -maxX), maxX),
            height: min(max(proposed.height, -maxY), maxY)
        )
    }

    static func dismissDragProgress(forTranslationY translationY: CGFloat) -> Double {
        let clamped = max(0, translationY)
        return min(1.0, Double(clamped / 260.0))
    }

    static func shouldDismissForDrag(
        translationY: CGFloat,
        predictedEndTranslationY: CGFloat
    ) -> Bool {
        translationY > dismissDistanceThreshold || predictedEndTranslationY > dismissDistanceThreshold * 1.6
    }
}

// MARK: - Mobile In-Place Lightbox Overlay

/// In-place frosted-glass lightbox overlay for iOS Agent and Bot conversations.
/// Keeps the underlying conversation visually continuous without pushing a modal page.
/// Supports swipe-down & backdrop tap dismissal, hardware keyboard `Esc` / `←` / `→`,
/// double-tap & pinch zoom, zoomed drag pan, multi-image gallery filmstrip,
/// Copy Image, Share / Save, Annotate handoff, and optional full viewer escalation.
struct MobileImageLightboxOverlay: View {
    @Binding var state: MobileImageLightboxState?
    let store: MobileStore
    var onAnnotate: ((MobileImageLightboxItem, UIImage) -> Void)? = nil
    var onOpenFullViewer: ((String) -> Void)? = nil

    @State private var loadedImage: UIImage?
    @State private var reloadToken = 0
    @State private var loadedTaskKey: String?
    @State private var isManualRefreshPending = false
    @State private var pixelDimensions: (width: Int, height: Int)?
    @State private var fileByteSize: UInt64?
    @State private var downloadProgress: RemoteFileTransferProgress?
    @State private var networkProgressFraction: Double?
    @State private var errorMessage: String?
    @State private var isLoading = false

    @State private var zoomScale: CGFloat = MobileImageLightboxZoom.minScale
    @State private var pinchBaseScale: CGFloat?
    @State private var panOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize?
    @State private var dismissDragY: CGFloat = 0

    @State private var copiedFeedback = false
    @State private var copiedResetTask: Task<Void, Never>?
    @State private var sharingImage: UIImage?
    @FocusState private var keyFocusActive: Bool

    var body: some View {
        if let activeState = state, let item = activeState.currentItem {
            lightboxBody(state: activeState, item: item)
                .transition(.opacity)
                .zIndex(900)
        }
    }

    @ViewBuilder
    private func lightboxBody(
        state activeState: MobileImageLightboxState,
        item: MobileImageLightboxItem
    ) -> some View {
        let dragProgress = MobileImageLightboxZoom.dismissDragProgress(forTranslationY: dismissDragY)
        let backdropOpacity = max(0.20, 1.0 - dragProgress * 0.78)
        let interactiveScale = max(0.86, 1.0 - CGFloat(dragProgress) * 0.14)
        let showGalleryChrome = activeState.items.count > 1

        GeometryReader { geo in
            let safeTop = geo.safeAreaInsets.top
            let safeBottom = geo.safeAreaInsets.bottom
            let topClearance = safeTop + 62
            let bottomClearance = safeBottom + (showGalleryChrome ? 84 : 28)
            let stageSize = CGSize(
                width: max(120, geo.size.width - 24),
                height: max(120, geo.size.height - topClearance - bottomClearance)
            )

            ZStack {
                // 1. Adaptive frosted scrim backdrop (tracks vertical swipe-to-dismiss live)
                ZStack {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                    Color.black.opacity(0.68)
                }
                .opacity(backdropOpacity)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    if zoomScale <= 1.01 {
                        dismiss()
                    }
                }

                // 2. Centered interactive image stage
                VStack(spacing: 0) {
                    Spacer().frame(height: topClearance)

                    ZStack {
                        if let image = loadedImage {
                            Image(uiImage: image)
                                .resizable()
                                .interpolation(.high)
                                .scaledToFit()
                                .frame(maxWidth: stageSize.width, maxHeight: stageSize.height)
                                .clipShape(
                                    RoundedRectangle(
                                        cornerRadius: zoomScale > 1.01 ? 0 : 12,
                                        style: .continuous
                                    )
                                )
                                .overlay(
                                    RoundedRectangle(
                                        cornerRadius: zoomScale > 1.01 ? 0 : 12,
                                        style: .continuous
                                    )
                                    .stroke(Color.white.opacity(0.14), lineWidth: 0.75)
                                )
                                .shadow(color: Color.black.opacity(0.45), radius: 24, y: 10)
                                .scaleEffect(zoomScale * interactiveScale)
                                .offset(
                                    x: panOffset.width,
                                    y: zoomScale > 1.01 ? panOffset.height : dismissDragY
                                )
                                .gesture(stageDragGesture(stageSize: stageSize, canNavigate: showGalleryChrome))
                                .simultaneousGesture(stageMagnifyGesture(stageSize: stageSize))
                                .onTapGesture(count: 2) {
                                    toggleDoubleTapZoom()
                                }
                                .contextMenu {
                                    imageContextMenu(item: item, image: image)
                                }
                        } else if let errorMessage {
                            errorCard(item: item, message: errorMessage)
                        } else {
                            loadingCard
                        }
                    }
                    .frame(width: stageSize.width, height: stageSize.height)

                    Spacer().frame(height: bottomClearance)
                }

                // 3. Top floating glass HUD
                VStack {
                    topHudBar(state: activeState, item: item, image: loadedImage)
                        .padding(.horizontal, 14)
                        .padding(.top, safeTop + 8)
                        .opacity(max(0, 1.0 - dragProgress * 2.2))
                    Spacer()
                }

                // 4. Bottom floating glass filmstrip + prev/next controls for multi-image sets
                if showGalleryChrome {
                    VStack {
                        Spacer()
                        bottomGalleryBar(state: activeState)
                            .padding(.horizontal, 16)
                            .padding(.bottom, safeBottom + 12)
                            .opacity(max(0, 1.0 - dragProgress * 2.2))
                    }
                }
            }
            .ignoresSafeArea()
        }
        .focusable()
        .focused($keyFocusActive)
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
        .onKeyPress(.leftArrow) {
            guard activeState.canNavigatePrevious else { return .ignored }
            navigate(by: -1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard activeState.canNavigateNext else { return .ignored }
            navigate(by: 1)
            return .handled
        }
        .onAppear {
            keyFocusActive = true
        }
        .task(id: "\(item.id)#\(reloadToken)") {
            let taskKey = "\(item.id)#\(reloadToken)"
            guard loadedTaskKey != taskKey else { return }
            let manual = isManualRefreshPending
            isManualRefreshPending = false
            prefetchAdjacentItems(in: activeState)
            await loadItem(item, isManualRefresh: manual)
            if !Task.isCancelled {
                loadedTaskKey = taskKey
            }
        }
        .onDisappear {
            copiedResetTask?.cancel()
            copiedResetTask = nil
            MobileImagePipeline.shared.cancelAllPrefetches()
            loadedImage = nil
            loadedTaskKey = nil
            downloadProgress = nil
            networkProgressFraction = nil
        }
        .sheet(isPresented: Binding(
            get: { sharingImage != nil },
            set: { if !$0 { sharingImage = nil } }
        )) {
            if let sharingImage {
                MobileLightboxShareSheet(items: [sharingImage])
                    .ignoresSafeArea()
            }
        }
    }

    // MARK: - Top Floating HUD

    private func topHudBar(
        state activeState: MobileImageLightboxState,
        item: MobileImageLightboxItem,
        image: UIImage?
    ) -> some View {
        HStack(spacing: 8) {
            // Left: counter badge + title + dimensions
            HStack(spacing: 7) {
                if activeState.items.count > 1 {
                    Text("\(activeState.currentIndex + 1)/\(activeState.items.count)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Theme.accentForeground)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Theme.accent.opacity(0.18), in: Capsule())
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let meta = metadataSubtitle {
                        Text(meta)
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(1)
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            // Right: quick action pills
            HStack(spacing: 4) {
                if case .remote(let deviceID, let path) = item.source {
                    Button {
                        guard !isLoading else { return }
                        MobileHaptics.light()
                        let accountID = store.activeAccountID ?? "default"
                        MobileImagePipeline.shared.invalidateImage(
                            accountID: accountID,
                            deviceID: deviceID,
                            path: path
                        )
                        isManualRefreshPending = true
                        reloadToken += 1
                    } label: {
                        Group {
                            if isLoading {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(.white.opacity(0.9))
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.9))
                            }
                        }
                        .frame(width: 30, height: 30)
                        .background(Color.white.opacity(0.08), in: Circle())
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isLoading)
                    .accessibilityLabel(String(localized: "Refresh"))
                }

                if let image {
                    hudIconButton(
                        systemImage: copiedFeedback ? "checkmark" : "doc.on.doc",
                        tint: copiedFeedback ? Theme.success : .white.opacity(0.9),
                        accessibilityLabel: String(localized: "Copy Image")
                    ) {
                        copyImage(image)
                    }

                    if item.supportsAnnotate, let onAnnotate {
                        hudIconButton(
                            systemImage: "mappin.and.ellipse",
                            tint: Theme.accentForeground,
                            accessibilityLabel: String(localized: "Annotate Pins")
                        ) {
                            let targetItem = item
                            let targetImage = image
                            dismiss()
                            onAnnotate(targetItem, targetImage)
                        }
                    }

                    hudIconButton(
                        systemImage: "square.and.arrow.up",
                        tint: .white.opacity(0.9),
                        accessibilityLabel: String(localized: "Share")
                    ) {
                        sharingImage = image
                    }
                }

                if let remotePath = item.remotePath, let onOpenFullViewer {
                    hudIconButton(
                        systemImage: "arrow.up.right.square",
                        tint: .white.opacity(0.88),
                        accessibilityLabel: String(localized: "Open Full Viewer")
                    ) {
                        dismiss()
                        onOpenFullViewer(remotePath)
                    }
                }

                hudIconButton(
                    systemImage: "xmark",
                    tint: .white.opacity(0.95),
                    accessibilityLabel: String(localized: "Close")
                ) {
                    dismiss()
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(white: 0.10, opacity: 0.72))
                )
        }
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.32), radius: 12, y: 4)
    }

    private func hudIconButton(
        systemImage: String,
        tint: Color,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(Color.white.opacity(0.08), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    private var metadataSubtitle: String? {
        var parts: [String] = []
        if let dims = pixelDimensions {
            parts.append("\(dims.width) × \(dims.height)")
        }
        if let bytes = fileByteSize, bytes > 0 {
            parts.append(RemoteFilesView.formatBytes(bytes))
        }
        if abs(zoomScale - 1.0) > 0.04 {
            parts.append("\(Int((zoomScale * 100).rounded()))%")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - Bottom Multi-Image Gallery Strip

    private func bottomGalleryBar(state activeState: MobileImageLightboxState) -> some View {
        HStack(spacing: 8) {
            Button {
                navigate(by: -1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white.opacity(activeState.canNavigatePrevious ? 0.92 : 0.30))
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!activeState.canNavigatePrevious)
            .accessibilityLabel(String(localized: "Previous Image"))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(Array(activeState.items.enumerated()), id: \.element.id) { index, thumbItem in
                        let isSelected = index == activeState.currentIndex
                        Button {
                            selectImage(at: index)
                        } label: {
                            ZStack(alignment: .bottomTrailing) {
                                MobileLightboxFilmstripThumbnail(
                                    item: thumbItem,
                                    store: store
                                )
                                if let ordinal = thumbItem.ordinal {
                                    Text("#\(ordinal)")
                                        .font(.system(size: 8.5, weight: .bold).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Color.black.opacity(0.72), in: Capsule())
                                        .padding(2)
                                }
                            }
                            .frame(width: 44, height: 34)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(
                                        isSelected ? Theme.accent : Color.white.opacity(0.20),
                                        lineWidth: isSelected ? 2 : 0.75
                                    )
                            )
                            .opacity(isSelected ? 1.0 : 0.65)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .fixedSize(horizontal: activeState.items.count <= 6, vertical: true)

            Button {
                navigate(by: 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white.opacity(activeState.canNavigateNext ? 0.92 : 0.30))
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!activeState.canNavigateNext)
            .accessibilityLabel(String(localized: "Next Image"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(white: 0.10, opacity: 0.72))
                )
        }
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 0.75)
        )
    }

    // MARK: - Loading, Error, & Context Menu

    private var loadingCard: some View {
        VStack(spacing: 12) {
            if let progress = downloadProgress, progress.totalBytes > 0 {
                ProgressView(value: progress.fractionCompleted)
                    .progressViewStyle(.circular)
                    .tint(Theme.accent)
                Text("\(Int(progress.fractionCompleted * 100))%")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
            } else if let fraction = networkProgressFraction, fraction > 0 {
                ProgressView(value: fraction)
                    .progressViewStyle(.circular)
                    .tint(Theme.accent)
                Text("\(Int(fraction * 100))%")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
            } else {
                ProgressView()
                    .tint(Theme.accent)
                Text(String(localized: "Loading…"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .background(Color(white: 0.12, opacity: 0.82), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 0.75)
        )
    }

    private func errorCard(item: MobileImageLightboxItem, message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.white.opacity(0.72))
            Text(String(localized: "Unable to load image"))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.68))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)
            HStack(spacing: 10) {
                if let remotePath = item.remotePath, let onOpenFullViewer {
                    Button(String(localized: "Open Full Viewer")) {
                        dismiss()
                        onOpenFullViewer(remotePath)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .controlSize(.small)
                }
                Button(String(localized: "Close")) {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accentSolidFill)
                .controlSize(.small)
            }
        }
        .padding(22)
        .background(Color(white: 0.12, opacity: 0.86), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.15), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private func imageContextMenu(item: MobileImageLightboxItem, image: UIImage) -> some View {
        Button {
            copyImage(image)
        } label: {
            Label(String(localized: "Copy Image"), systemImage: "doc.on.doc")
        }

        if let remotePath = item.remotePath {
            Button {
                UIPasteboard.general.string = remotePath
                MobileHaptics.success()
            } label: {
                Label(String(localized: "Copy Path"), systemImage: "link")
            }
        }

        Button {
            sharingImage = image
        } label: {
            Label(String(localized: "Share"), systemImage: "square.and.arrow.up")
        }

        if item.supportsAnnotate, let onAnnotate {
            Button {
                let targetItem = item
                let targetImage = image
                dismiss()
                onAnnotate(targetItem, targetImage)
            } label: {
                Label(String(localized: "Annotate Pins"), systemImage: "mappin.and.ellipse")
            }
        }

        if let remotePath = item.remotePath, let onOpenFullViewer {
            Button {
                dismiss()
                onOpenFullViewer(remotePath)
            } label: {
                Label(String(localized: "Open Full Viewer"), systemImage: "arrow.up.right.square")
            }
        }
    }

    // MARK: - Gestures

    private func stageDragGesture(stageSize: CGSize, canNavigate: Bool) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                if zoomScale > 1.01 {
                    if dragStartOffset == nil {
                        dragStartOffset = panOffset
                    }
                    let base = dragStartOffset ?? .zero
                    panOffset = MobileImageLightboxZoom.clampedOffset(
                        CGSize(
                            width: base.width + value.translation.width,
                            height: base.height + value.translation.height
                        ),
                        stageSize: stageSize,
                        zoomScale: zoomScale
                    )
                } else {
                    let dy = value.translation.height
                    let dx = value.translation.width
                    if dy > 0 && abs(dy) >= abs(dx) * 0.85 {
                        dismissDragY = dy
                    }
                }
            }
            .onEnded { value in
                if zoomScale > 1.01 {
                    dragStartOffset = nil
                    return
                }
                if dismissDragY > 0 {
                    if MobileImageLightboxZoom.shouldDismissForDrag(
                        translationY: value.translation.height,
                        predictedEndTranslationY: value.predictedEndTranslation.height
                    ) {
                        dismiss()
                    } else {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            dismissDragY = 0
                        }
                    }
                    return
                }
                if canNavigate, abs(value.translation.width) > 56, abs(value.translation.width) > abs(value.translation.height) {
                    if value.translation.width < 0 {
                        navigate(by: 1)
                    } else {
                        navigate(by: -1)
                    }
                }
            }
    }

    private func stageMagnifyGesture(stageSize: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if pinchBaseScale == nil {
                    pinchBaseScale = zoomScale
                }
                let next = MobileImageLightboxZoom.clampScale((pinchBaseScale ?? 1.0) * value.magnification)
                zoomScale = next
                panOffset = MobileImageLightboxZoom.clampedOffset(
                    panOffset,
                    stageSize: stageSize,
                    zoomScale: next
                )
            }
            .onEnded { _ in
                pinchBaseScale = nil
                if zoomScale < 1.04 {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                        zoomScale = MobileImageLightboxZoom.minScale
                        panOffset = .zero
                    }
                }
            }
    }

    private func toggleDoubleTapZoom() {
        let next = MobileImageLightboxZoom.toggledDoubleTapScale(from: zoomScale)
        withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
            zoomScale = next
            if next <= 1.01 {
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
        zoomScale = MobileImageLightboxZoom.minScale
        pinchBaseScale = nil
        panOffset = .zero
        dragStartOffset = nil
        dismissDragY = 0
    }

    private func dismiss() {
        MobileHaptics.selection()
        withAnimation(.easeOut(duration: 0.16)) {
            state = nil
        }
    }

    private func copyImage(_ image: UIImage) {
        UIPasteboard.general.image = image
        MobileHaptics.success()
        copiedFeedback = true
        copiedResetTask?.cancel()
        copiedResetTask = Task {
            try? await Task.sleep(for: .milliseconds(1350))
            guard !Task.isCancelled else { return }
            copiedFeedback = false
        }
    }

    // MARK: - Loading Local, Network & Remote Images via Nuke

    private func prefetchAdjacentItems(in activeState: MobileImageLightboxState) {
        guard activeState.items.count > 1 else { return }
        let neighborIndices = [activeState.currentIndex + 1, activeState.currentIndex - 1]
            .filter { activeState.items.indices.contains($0) }
        var remoteByDevice: [String: [String]] = [:]
        var networkURLs: [URL] = []
        for idx in neighborIndices {
            switch activeState.items[idx].source {
            case .remote(let deviceID, let path):
                remoteByDevice[deviceID, default: []].append(path)
            case .network(let url):
                networkURLs.append(url)
            case .local:
                break
            }
        }
        for (deviceID, paths) in remoteByDevice {
            MobileImagePipeline.shared.prefetchRemoteImages(
                store: store,
                deviceID: deviceID,
                paths: paths
            )
        }
        for url in networkURLs {
            let request = MobileImagePipeline.makeRequest(
                url: url,
                maxPixelSize: MobileImagePipeline.fullDisplayMaxPixelSize,
                priority: .low
            )
            _ = MobileImagePipeline.shared.pipeline.imageTask(with: request)
        }
    }

    private func loadItem(_ item: MobileImageLightboxItem, isManualRefresh: Bool = false) async {
        if !isManualRefresh {
            resetZoomAndPan()
        }
        errorMessage = nil
        downloadProgress = nil
        networkProgressFraction = nil

        switch item.source {
        case .local(let image):
            loadedImage = image
            isLoading = false
            fileByteSize = nil
            if let cg = image.cgImage {
                pixelDimensions = (cg.width, cg.height)
            } else {
                pixelDimensions = (Int(image.size.width * image.scale), Int(image.size.height * image.scale))
            }

        case .network(let url):
            let request = MobileImagePipeline.makeRequest(
                url: url,
                maxPixelSize: MobileImagePipeline.fullDisplayMaxPixelSize,
                priority: .high
            )
            if let mem = MobileImagePipeline.shared.pipeline.cache.cachedImage(for: request, caches: [.memory]) {
                loadedImage = mem.image
                pixelDimensions = MobileImagePipeline.pixelDimensions(for: mem.image, cachedData: nil)
                fileByteSize = nil
                isLoading = false
                return
            }
            loadedImage = nil
            pixelDimensions = nil
            fileByteSize = nil
            isLoading = true
            defer { isLoading = false }
            do {
                let loaded = try await MobileImagePipeline.shared.loadNetworkImage(
                    url: url,
                    maxPixelSize: MobileImagePipeline.fullDisplayMaxPixelSize,
                    priority: .high,
                    onProgress: { fraction in
                        networkProgressFraction = fraction
                    }
                )
                guard !Task.isCancelled else { return }
                networkProgressFraction = nil
                loadedImage = loaded.image
                pixelDimensions = loaded.pixelDimensions
                fileByteSize = loaded.fileByteSize > 0 ? loaded.fileByteSize : nil
            } catch is CancellationError where Task.isCancelled {
                return
            } catch {
                networkProgressFraction = nil
                errorMessage = error.localizedDescription
            }

        case .remote(let deviceID, let path):
            let accountID = store.activeAccountID ?? "default"
            if !isManualRefresh,
               let mem = MobileImagePipeline.shared.cachedMemoryImage(
                accountID: accountID,
                deviceID: deviceID,
                path: path
            ) {
                loadedImage = mem.image
                pixelDimensions = mem.pixelDimensions
                fileByteSize = mem.fileByteSize
                isLoading = false
                if MobileImagePipeline.shared.isImmutableCachedImage(
                    accountID: accountID,
                    deviceID: deviceID,
                    path: path
                ) {
                    return
                }
            } else {
                if !isManualRefresh {
                    loadedImage = nil
                    pixelDimensions = nil
                    fileByteSize = nil
                }
                isLoading = true
            }
            defer { isLoading = false }

            do {
                let loaded = try await MobileImagePipeline.shared.loadRemoteImage(
                    store: store,
                    deviceID: deviceID,
                    path: path,
                    maxPixelSize: MobileImagePipeline.fullDisplayMaxPixelSize,
                    priority: .high,
                    onImmediateCacheHit: { hit in
                        loadedImage = hit.image
                        pixelDimensions = hit.pixelDimensions
                        fileByteSize = hit.fileByteSize
                        isLoading = false
                    },
                    onProgress: { progress in
                        if loadedImage == nil {
                            downloadProgress = progress
                        }
                    }
                )
                guard !Task.isCancelled else { return }
                downloadProgress = nil
                loadedImage = loaded.image
                pixelDimensions = loaded.pixelDimensions
                fileByteSize = loaded.fileByteSize
            } catch is CancellationError where Task.isCancelled {
                return
            } catch {
                downloadProgress = nil
                if let apiError = error as? RemoteAPIError, apiError.unauthorized {
                    store.handle(error)
                    return
                }
                if loadedImage == nil {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

private struct MobileLightboxFilmstripThumbnail: View {
    let item: MobileImageLightboxItem
    let store: MobileStore

    @State private var thumbnail: UIImage?

    var body: some View {
        Group {
            if let local = item.localPreviewImage {
                Image(uiImage: local)
                    .resizable()
                    .scaledToFill()
            } else if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .overlay {
                        Image(systemName: "photo")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.65))
                    }
            }
        }
        .frame(width: 44, height: 34)
        .clipped()
        .task(id: item.id) {
            switch item.source {
            case .local:
                return
            case .remote(let deviceID, let path):
                let accountID = store.activeAccountID ?? "default"
                if let cached = MobileImagePipeline.shared.cachedMemoryImage(
                    accountID: accountID,
                    deviceID: deviceID,
                    path: path,
                    maxPixelSize: MobileImagePipeline.filmstripThumbnailMaxPixelSize
                ) {
                    thumbnail = cached.image
                    return
                }
                thumbnail = await MobileImagePipeline.shared.loadRemoteThumbnail(
                    store: store,
                    deviceID: deviceID,
                    path: path
                )
            case .network(let url):
                if let loaded = try? await MobileImagePipeline.shared.loadNetworkImage(
                    url: url,
                    maxPixelSize: MobileImagePipeline.filmstripThumbnailMaxPixelSize,
                    priority: .low
                ) {
                    thumbnail = loaded.image
                }
            }
        }
    }
}

private struct MobileLightboxShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
