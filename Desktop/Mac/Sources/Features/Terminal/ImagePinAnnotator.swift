import AppKit
import AdeckHUD
import CoreGraphics
import CoreText
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Models

enum ImagePinAnnotationTool: String, CaseIterable, Identifiable, Sendable {
    case pin
    case box

    var id: Self { self }
}

struct ImagePinAnnotationItem: Identifiable, Codable, Equatable, Sendable {
    enum Kind: Codable, Equatable, Sendable {
        case pin(x: Double, y: Double)
        case box(x: Double, y: Double, width: Double, height: Double)
    }

    let id: UUID
    var index: Int
    var kind: Kind
    var note: String

    init(id: UUID = UUID(), index: Int, kind: Kind, note: String = "") {
        self.id = id
        self.index = max(1, index)
        self.kind = kind
        self.note = note
    }
}

// MARK: - Prompt Formatter

enum ImagePinAnnotationPromptFormatter {
    static func format(
        imagePath: String,
        annotations: [ImagePinAnnotationItem]
    ) -> String {
        var lines: [String] = [
            "Attached annotated image: \(imagePath)",
        ]

        let sorted = annotations.sorted { $0.index < $1.index }
        if !sorted.isEmpty {
            lines.append("")
            lines.append("Image annotations:")
            for item in sorted {
                let kindLabel: String
                switch item.kind {
                case .pin: kindLabel = "Pin"
                case .box: kindLabel = "Box"
                }
                let trimmed = item.note.trimmingCharacters(in: .whitespacesAndNewlines)
                let body = trimmed.isEmpty ? "(marked region)" : trimmed
                lines.append("\(item.index). [\(kindLabel)] \(body)")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func appending(_ formatted: String, to existingDraft: String) -> String {
        let existing = existingDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !existing.isEmpty else { return formatted }
        return "\(existing)\n\n\(formatted)"
    }
}

// MARK: - High-DPI CoreGraphics Renderer

enum ImagePinAnnotationRenderer {
    static func render(
        sourceImage: NSImage,
        annotations: [ImagePinAnnotationItem]
    ) -> Data? {
        guard let cgImage = sourceImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        return render(cgImage: cgImage, annotations: annotations)
    }

    static func render(
        cgImage: CGImage,
        annotations: [ImagePinAnnotationItem]
    ) -> Data? {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(cgImage, in: fullRect)

        // Flip to top-left origin so normalized (0..1) coordinates match SwiftUI.
        context.saveGState()
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)

        let minDim = CGFloat(min(width, height))
        let pinRadius = max(14, min(32, minDim * 0.024))
        let lineWidth = max(2.5, min(6, minDim * 0.004))
        let accentColor = CGColor(red: 0.94, green: 0.27, blue: 0.27, alpha: 1.0)
        let boxFillColor = CGColor(red: 0.94, green: 0.27, blue: 0.27, alpha: 0.12)
        let whiteColor = CGColor(red: 1, green: 1, blue: 1, alpha: 1)

        for item in annotations.sorted(by: { $0.index < $1.index }) {
            switch item.kind {
            case let .pin(nx, ny):
                let cx = CGFloat(min(max(nx, 0), 1)) * CGFloat(width)
                let cy = CGFloat(min(max(ny, 0), 1)) * CGFloat(height)
                drawNumberedBadge(
                    in: context,
                    center: CGPoint(x: cx, y: cy),
                    radius: pinRadius,
                    number: item.index,
                    fill: accentColor,
                    stroke: whiteColor,
                    borderWidth: max(2, lineWidth * 0.85)
                )

            case let .box(nx, ny, nw, nh):
                let rx = CGFloat(min(max(nx, 0), 1)) * CGFloat(width)
                let ry = CGFloat(min(max(ny, 0), 1)) * CGFloat(height)
                let rw = CGFloat(min(max(nw, 0), 1)) * CGFloat(width)
                let rh = CGFloat(min(max(nh, 0), 1)) * CGFloat(height)
                let rect = CGRect(x: rx, y: ry, width: rw, height: rh)
                let cornerRadius = max(6, min(14, min(rw, rh) * 0.12))
                let path = CGPath(
                    roundedRect: rect,
                    cornerWidth: cornerRadius,
                    cornerHeight: cornerRadius,
                    transform: nil
                )

                context.saveGState()
                context.addPath(path)
                context.setFillColor(boxFillColor)
                context.fillPath()
                context.addPath(path)
                context.setStrokeColor(accentColor)
                context.setLineWidth(lineWidth)
                context.strokePath()
                context.restoreGState()

                let badgeCenter = CGPoint(
                    x: min(max(rect.minX, pinRadius), CGFloat(width) - pinRadius),
                    y: min(max(rect.minY, pinRadius), CGFloat(height) - pinRadius)
                )
                drawNumberedBadge(
                    in: context,
                    center: badgeCenter,
                    radius: pinRadius * 0.85,
                    number: item.index,
                    fill: accentColor,
                    stroke: whiteColor,
                    borderWidth: max(2, lineWidth * 0.75)
                )
            }
        }

        context.restoreGState()

        guard let outputCGImage = context.makeImage() else { return nil }
        let bitmap = NSBitmapImageRep(cgImage: outputCGImage)
        return bitmap.representation(using: .png, properties: [:])
    }

    static func saveAnnotatedImage(_ pngData: Data) -> URL? {
        let fm = FileManager.default
        let appDir = Bundle.main.bundleIdentifier ?? "dev.adeck.mac"
        let folder = fm.temporaryDirectory
            .appendingPathComponent(appDir, isDirectory: true)
            .appendingPathComponent("AnnotatedImages", isDirectory: true)
        do {
            try fm.createDirectory(
                at: folder,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let url = folder.appendingPathComponent("annotated-\(UUID().uuidString.prefix(8)).png")
            try pngData.write(to: url, options: [.atomic])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return url
        } catch {
            return nil
        }
    }

    static func imageFromPasteboard() -> NSImage? {
        let pasteboard = NSPasteboard.general
        if let image = NSImage(pasteboard: pasteboard) {
            return image
        }
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] {
            for url in urls where url.isFileURL {
                if let image = NSImage(contentsOf: url) {
                    return image
                }
            }
        }
        return nil
    }

    private static func drawNumberedBadge(
        in context: CGContext,
        center: CGPoint,
        radius: CGFloat,
        number: Int,
        fill: CGColor,
        stroke: CGColor,
        borderWidth: CGFloat
    ) {
        let circle = CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        )

        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: 2),
            blur: max(3, radius * 0.25),
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.35)
        )
        context.setFillColor(fill)
        context.fillEllipse(in: circle)
        context.restoreGState()

        context.saveGState()
        context.setStrokeColor(stroke)
        context.setLineWidth(borderWidth)
        context.strokeEllipse(in: circle)
        context.restoreGState()

        // Draw centered number using CoreText in unflipped local coords.
        let text = "\(number)"
        let fontSize = radius * (text.count > 1 ? 0.95 : 1.15)
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)

        context.saveGState()
        context.translateBy(x: center.x, y: center.y)
        context.scaleBy(x: 1, y: -1)
        context.textPosition = CGPoint(
            x: -bounds.width / 2 - bounds.origin.x,
            y: -bounds.height / 2 - bounds.origin.y
        )
        CTLineDraw(line, context)
        context.restoreGState()
    }
}

// MARK: - Interactive macOS Annotation Sheet

struct ImagePinAnnotationSheet: View {
    let initialImage: NSImage?
    let onComplete: (URL, [ImagePinAnnotationItem]) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var sourceImage: NSImage?
    @State private var tool: ImagePinAnnotationTool = .pin
    @State private var annotations: [ImagePinAnnotationItem] = []
    @State private var selectedID: UUID?
    @State private var dragStart: CGPoint?
    @State private var dragCurrent: CGPoint?
    @State private var errorMessage: String?
    @State private var copiedImageFeedback = false
    @State private var copiedImageResetTask: Task<Void, Never>?

    init(
        initialImage: NSImage? = nil,
        onComplete: @escaping (URL, [ImagePinAnnotationItem]) -> Void
    ) {
        self.initialImage = initialImage
        self.onComplete = onComplete
        _sourceImage = State(initialValue: initialImage ?? ImagePinAnnotationRenderer.imageFromPasteboard())
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HStack(spacing: 0) {
                canvasArea
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                notesSidebar
                    .frame(width: 280)
            }
            Divider()
            footerBar
        }
        .frame(minWidth: 820, minHeight: 540)
        .background(Color(nsColor: .windowBackgroundColor))
        .onDisappear {
            copiedImageResetTask?.cancel()
            copiedImageResetTask = nil
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Image(systemName: "mappin.and.ellipse")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.red)
            Text("Annotate Image")
                .font(.system(size: 13, weight: .semibold))

            Picker("", selection: $tool) {
                Label("Pin", systemImage: "mappin.circle.fill").tag(ImagePinAnnotationTool.pin)
                Label("Box", systemImage: "rectangle.dashed").tag(ImagePinAnnotationTool.box)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 150)

            Spacer()

            Button {
                copyCurrentImage()
            } label: {
                Label(
                    copiedImageFeedback
                        ? String(localized: "Copied")
                        : String(localized: "Copy Image"),
                    systemImage: copiedImageFeedback ? "checkmark" : "doc.on.doc"
                )
                .font(.system(size: 11.5))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(sourceImage == nil)
            .help(String(localized: "Copy Image"))

            Button {
                if let img = ImagePinAnnotationRenderer.imageFromPasteboard() {
                    sourceImage = img
                    annotations.removeAll()
                    errorMessage = nil
                } else {
                    errorMessage = String(localized: "No image found in clipboard.")
                }
            } label: {
                Label("Paste", systemImage: "doc.on.clipboard")
                    .font(.system(size: 11.5))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                pickImageFile()
            } label: {
                Label("Choose Image…", systemImage: "photo")
                    .font(.system(size: 11.5))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            if !annotations.isEmpty {
                Button {
                    annotations.removeLast()
                    renumber()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Undo last annotation")

                Button(role: .destructive) {
                    annotations.removeAll()
                    selectedID = nil
                } label: {
                    Text("Clear")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var canvasArea: some View {
        ZStack {
            Color(nsColor: .underPageBackgroundColor)
            if let sourceImage {
                GeometryReader { proxy in
                    let fitted = Self.aspectFitRect(
                        imageSize: sourceImage.size,
                        in: proxy.size.insetBy(dx: 24, dy: 24)
                    )
                    ZStack(alignment: .topLeading) {
                        Image(nsImage: sourceImage)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: fitted.width, height: fitted.height)
                            .position(x: fitted.midX, y: fitted.midY)
                            .shadow(color: .black.opacity(0.25), radius: 8, y: 2)

                        // Render placed pins & boxes
                        ForEach(annotations) { item in
                            annotationOverlay(item, in: fitted)
                        }

                        // Render live drag box preview
                        if tool == .box, let start = dragStart, let current = dragCurrent {
                            let rect = CGRect(
                                x: min(start.x, current.x),
                                y: min(start.y, current.y),
                                width: abs(current.x - start.x),
                                height: abs(current.y - start.y)
                            )
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.red.opacity(0.14))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .stroke(Color.red, style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
                                )
                                .frame(width: rect.width, height: rect.height)
                                .position(x: rect.midX, y: rect.midY)
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .contextMenu {
                        Button {
                            copyCurrentImage()
                        } label: {
                            Label(String(localized: "Copy Image"), systemImage: "doc.on.doc")
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                guard fitted.width > 1, fitted.height > 1 else { return }
                                if tool == .box {
                                    let clampedStart = clampPoint(value.startLocation, to: fitted)
                                    let clampedCurrent = clampPoint(value.location, to: fitted)
                                    dragStart = clampedStart
                                    dragCurrent = clampedCurrent
                                }
                            }
                            .onEnded { value in
                                guard fitted.width > 1, fitted.height > 1 else { return }
                                defer {
                                    dragStart = nil
                                    dragCurrent = nil
                                }
                                let clampedEnd = clampPoint(value.location, to: fitted)
                                if tool == .pin {
                                    let nx = Double((clampedEnd.x - fitted.minX) / fitted.width)
                                    let ny = Double((clampedEnd.y - fitted.minY) / fitted.height)
                                    let item = ImagePinAnnotationItem(
                                        index: annotations.count + 1,
                                        kind: .pin(x: nx, y: ny)
                                    )
                                    annotations.append(item)
                                    selectedID = item.id
                                } else if let start = dragStart {
                                    let rect = CGRect(
                                        x: min(start.x, clampedEnd.x),
                                        y: min(start.y, clampedEnd.y),
                                        width: abs(clampedEnd.x - start.x),
                                        height: abs(clampedEnd.y - start.y)
                                    )
                                    guard rect.width >= 10, rect.height >= 10 else { return }
                                    let item = ImagePinAnnotationItem(
                                        index: annotations.count + 1,
                                        kind: .box(
                                            x: Double((rect.minX - fitted.minX) / fitted.width),
                                            y: Double((rect.minY - fitted.minY) / fitted.height),
                                            width: Double(rect.width / fitted.width),
                                            height: Double(rect.height / fitted.height)
                                        )
                                    )
                                    annotations.append(item)
                                    selectedID = item.id
                                }
                            }
                    )
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text("Paste a screenshot or choose an image to annotate")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Button("Paste from Clipboard") {
                            if let img = ImagePinAnnotationRenderer.imageFromPasteboard() {
                                sourceImage = img
                                errorMessage = nil
                            } else {
                                errorMessage = String(localized: "No image found in clipboard.")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Choose Image…") {
                            pickImageFile()
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func annotationOverlay(_ item: ImagePinAnnotationItem, in fitted: CGRect) -> some View {
        let isSelected = selectedID == item.id
        switch item.kind {
        case let .pin(nx, ny):
            let x = fitted.minX + CGFloat(nx) * fitted.width
            let y = fitted.minY + CGFloat(ny) * fitted.height
            numberedBadge(item.index, highlighted: isSelected)
                .position(x: x, y: y)
                .onTapGesture { selectedID = item.id }

        case let .box(nx, ny, nw, nh):
            let rect = CGRect(
                x: fitted.minX + CGFloat(nx) * fitted.width,
                y: fitted.minY + CGFloat(ny) * fitted.height,
                width: CGFloat(nw) * fitted.width,
                height: CGFloat(nh) * fitted.height
            )
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.red.opacity(isSelected ? 0.20 : 0.10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(Color.red, lineWidth: isSelected ? 2.5 : 2)
                    )
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                numberedBadge(item.index, highlighted: isSelected)
                    .position(x: rect.minX, y: rect.minY)
            }
            .onTapGesture { selectedID = item.id }
        }
    }

    private func numberedBadge(_ number: Int, highlighted: Bool) -> some View {
        Text("\(number)")
            .font(.system(size: 11, weight: .bold).monospacedDigit())
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(Circle().fill(Color.red))
            .overlay(
                Circle().stroke(
                    highlighted ? Color.yellow : Color.white,
                    lineWidth: highlighted ? 2.5 : 2
                )
            )
            .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
    }

    private var notesSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Notes")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("\(annotations.count)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            Divider()

            if annotations.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: tool == .pin ? "mappin.circle" : "rectangle.dashed")
                        .font(.system(size: 22))
                        .foregroundStyle(.tertiary)
                    Text(
                        tool == .pin
                            ? String(localized: "Click anywhere on the image to drop a numbered pin.")
                            : String(localized: "Drag on the image to draw a numbered highlight box.")
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach($annotations) { $item in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 6) {
                                    Text("#\(item.index)")
                                        .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(Capsule().fill(Color.red))
                                    Text(item.isPin ? String(localized: "Pin") : String(localized: "Box"))
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button {
                                        removeAnnotation(item.id)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                                TextField("Describe what to change…", text: $item.note, axis: .vertical)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 11.5))
                                    .lineLimit(2...4)
                            }
                            .padding(8)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(selectedID == item.id ? AdeckHighlight.accent.opacity(0.10) : Color(nsColor: .controlBackgroundColor))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(selectedID == item.id ? AdeckHighlight.accent.opacity(0.45) : Color.primary.opacity(0.08), lineWidth: 1)
                            )
                            .onTapGesture { selectedID = item.id }
                        }
                    }
                    .padding(10)
                }
            }
        }
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
            } else {
                Text("Numbered pins and boxes are rendered into the image and paired with your notes.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Attach Annotated Image") {
                exportAndComplete()
            }
            .buttonStyle(.borderedProminent)
            .disabled(sourceImage == nil)
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func removeAnnotation(_ id: UUID) {
        annotations.removeAll { $0.id == id }
        if selectedID == id { selectedID = nil }
        renumber()
    }

    private func renumber() {
        for idx in annotations.indices {
            annotations[idx].index = idx + 1
        }
    }

    private func pickImageFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .gif, .webP, .heic]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url, let image = NSImage(contentsOf: url) {
            sourceImage = image
            annotations.removeAll()
            selectedID = nil
            errorMessage = nil
        }
    }

    private func copyCurrentImage() {
        guard let sourceImage else { return }
        let copied: Bool
        if annotations.isEmpty {
            copied = AdeckImageClipboard.copyImage(sourceImage)
        } else if let pngData = ImagePinAnnotationRenderer.render(
            sourceImage: sourceImage,
            annotations: annotations
        ) {
            copied = AdeckImageClipboard.copyImage(data: pngData, displayName: "annotated.png")
        } else {
            copied = AdeckImageClipboard.copyImage(sourceImage)
        }
        guard copied else { return }
        copiedImageFeedback = true
        copiedImageResetTask?.cancel()
        copiedImageResetTask = Task {
            try? await Task.sleep(for: .milliseconds(1350))
            guard !Task.isCancelled else { return }
            copiedImageFeedback = false
        }
    }

    private func exportAndComplete() {
        guard let sourceImage,
              let pngData = ImagePinAnnotationRenderer.render(
                  sourceImage: sourceImage,
                  annotations: annotations
              ),
              let savedURL = ImagePinAnnotationRenderer.saveAnnotatedImage(pngData) else {
            errorMessage = String(localized: "Failed to render annotated image.")
            return
        }
        onComplete(savedURL, annotations)
        dismiss()
    }

    private func clampPoint(_ point: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, rect.minX), rect.maxX),
            y: min(max(point.y, rect.minY), rect.maxY)
        )
    }

    private static func aspectFitRect(imageSize: NSSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              container.width > 0, container.height > 0 else {
            return CGRect(x: 12, y: 12, width: max(1, container.width), height: max(1, container.height))
        }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(
            x: 12 + (container.width - w) / 2,
            y: 12 + (container.height - h) / 2,
            width: w,
            height: h
        )
    }
}

private extension CGSize {
    func insetBy(dx: CGFloat, dy: CGFloat) -> CGSize {
        CGSize(width: max(1, width - dx), height: max(1, height - dy))
    }
}

private extension ImagePinAnnotationItem {
    var isPin: Bool {
        if case .pin = kind { return true }
        return false
    }
}
