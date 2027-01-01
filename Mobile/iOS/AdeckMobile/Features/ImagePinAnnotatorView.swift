import SwiftUI
import UIKit

enum MobileImageAnnotationTool: String, CaseIterable, Identifiable, Sendable {
    case pin
    case box

    var id: Self { self }
}

struct MobileImageAnnotationItem: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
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

    var isPin: Bool {
        if case .pin = kind { return true }
        return false
    }
}

enum MobileImageAnnotationPromptFormatter {
    static func formatNotes(_ items: [MobileImageAnnotationItem]) -> String? {
        let sorted = items.sorted { $0.index < $1.index }
        guard !sorted.isEmpty else { return nil }
        var lines = ["Image annotations:"]
        for item in sorted {
            let kindLabel = item.isPin ? "Pin" : "Box"
            let trimmed = item.note.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = trimmed.isEmpty ? "(marked region)" : trimmed
            lines.append("\(item.index). [\(kindLabel)] \(body)")
        }
        return lines.joined(separator: "\n")
    }

    static func appendingNotes(_ items: [MobileImageAnnotationItem], to draft: String) -> String {
        guard let block = formatNotes(items) else { return draft }
        let existing = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !existing.isEmpty else { return block }
        return "\(existing)\n\n\(block)"
    }
}

@MainActor
enum MobileImageAnnotationRenderer {
    static func render(
        source: UIImage,
        annotations: [MobileImageAnnotationItem]
    ) -> UIImage {
        let size = source.size
        guard size.width > 0, size.height > 0 else { return source }
        let format = UIGraphicsImageRendererFormat()
        format.scale = source.scale
        format.opaque = true

        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            UIColor.white.setFill()
            cg.fill(CGRect(origin: .zero, size: size))
            source.draw(in: CGRect(origin: .zero, size: size))

            let minDim = min(size.width, size.height)
            let pinRadius = max(12, min(28, minDim * 0.028))
            let lineWidth = max(2.5, min(5, minDim * 0.005))

            for item in annotations.sorted(by: { $0.index < $1.index }) {
                switch item.kind {
                case let .pin(nx, ny):
                    let center = CGPoint(
                        x: CGFloat(min(max(nx, 0), 1)) * size.width,
                        y: CGFloat(min(max(ny, 0), 1)) * size.height
                    )
                    drawBadge(
                        in: cg,
                        center: center,
                        radius: pinRadius,
                        number: item.index,
                        borderWidth: max(2, lineWidth * 0.8)
                    )

                case let .box(nx, ny, nw, nh):
                    let rect = CGRect(
                        x: CGFloat(min(max(nx, 0), 1)) * size.width,
                        y: CGFloat(min(max(ny, 0), 1)) * size.height,
                        width: CGFloat(min(max(nw, 0), 1)) * size.width,
                        height: CGFloat(min(max(nh, 0), 1)) * size.height
                    )
                    let path = UIBezierPath(
                        roundedRect: rect,
                        cornerRadius: max(6, min(14, min(rect.width, rect.height) * 0.12))
                    )
                    UIColor.systemRed.withAlphaComponent(0.14).setFill()
                    path.fill()
                    UIColor.systemRed.setStroke()
                    path.lineWidth = lineWidth
                    path.stroke()

                    let badgeCenter = CGPoint(
                        x: min(max(rect.minX, pinRadius), size.width - pinRadius),
                        y: min(max(rect.minY, pinRadius), size.height - pinRadius)
                    )
                    drawBadge(
                        in: cg,
                        center: badgeCenter,
                        radius: pinRadius * 0.85,
                        number: item.index,
                        borderWidth: max(2, lineWidth * 0.75)
                    )
                }
            }
        }
    }

    private static func drawBadge(
        in cg: CGContext,
        center: CGPoint,
        radius: CGFloat,
        number: Int,
        borderWidth: CGFloat
    ) {
        let circle = CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        )
        cg.saveGState()
        cg.setShadow(
            offset: CGSize(width: 0, height: 2),
            blur: 4,
            color: UIColor.black.withAlphaComponent(0.35).cgColor
        )
        UIColor.systemRed.setFill()
        UIBezierPath(ovalIn: circle).fill()
        cg.restoreGState()

        let strokePath = UIBezierPath(ovalIn: circle)
        UIColor.white.setStroke()
        strokePath.lineWidth = borderWidth
        strokePath.stroke()

        let text = "\(number)" as NSString
        let fontSize = radius * (text.length > 1 ? 0.95 : 1.15)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.boldSystemFont(ofSize: fontSize),
            .foregroundColor: UIColor.white,
        ]
        let textSize = text.size(withAttributes: attrs)
        let textOrigin = CGPoint(
            x: center.x - textSize.width / 2,
            y: center.y - textSize.height / 2
        )
        text.draw(at: textOrigin, withAttributes: attrs)
    }
}

struct ImagePinAnnotatorView: View {
    let sourceImage: UIImage
    let onApply: (UIImage, [MobileImageAnnotationItem]) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var tool: MobileImageAnnotationTool = .pin
    @State private var annotations: [MobileImageAnnotationItem] = []
    @State private var selectedID: UUID?
    @FocusState private var focusedNoteID: UUID?
    @GestureState private var activeBoxDrag: (start: CGPoint, current: CGPoint)?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Tool", selection: $tool) {
                    Label("Pin", systemImage: "mappin.circle.fill").tag(MobileImageAnnotationTool.pin)
                    Label("Box", systemImage: "rectangle.dashed").tag(MobileImageAnnotationTool.box)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                canvas
                    .frame(maxWidth: .infinity)
                    .frame(height: 300)
                    .background(Theme.surfaceDeep)

                Divider().overlay(Theme.border)

                notesList
            }
            .background(Theme.bg)
            .navigationTitle("Annotate Image")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        if !annotations.isEmpty {
                            Button {
                                let removed = annotations.removeLast()
                                if selectedID == removed.id { selectedID = nil }
                                if focusedNoteID == removed.id { focusedNoteID = nil }
                                renumber()
                                MobileHaptics.light()
                            } label: {
                                Image(systemName: "arrow.uturn.backward")
                            }
                            .accessibilityLabel(Text("Undo"))
                        }
                        Button("Apply") {
                            let rendered = MobileImageAnnotationRenderer.render(
                                source: sourceImage,
                                annotations: annotations
                            )
                            MobileHaptics.success()
                            onApply(rendered, annotations)
                            dismiss()
                        }
                        .fontWeight(.semibold)
                        .disabled(annotations.isEmpty)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var canvas: some View {
        GeometryReader { proxy in
            let fitted = Self.aspectFitRect(imageSize: sourceImage.size, in: proxy.size)
            ZStack(alignment: .topLeading) {
                Image(uiImage: sourceImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: fitted.width, height: fitted.height)
                    .position(x: fitted.midX, y: fitted.midY)

                ForEach(annotations) { item in
                    annotationOverlay(item, in: fitted)
                }

                if tool == .box, let drag = activeBoxDrag {
                    let rect = CGRect(
                        x: min(drag.start.x, drag.current.x),
                        y: min(drag.start.y, drag.current.y),
                        width: abs(drag.current.x - drag.start.x),
                        height: abs(drag.current.y - drag.start.y)
                    )
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Theme.danger.opacity(0.16))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Theme.danger, style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
                        )
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($activeBoxDrag) { value, state, _ in
                        guard tool == .box,
                              fitted.width > 1,
                              fitted.height > 1,
                              fitted.contains(value.startLocation) else { return }
                        state = (
                            start: clamp(value.startLocation, to: fitted),
                            current: clamp(value.location, to: fitted)
                        )
                    }
                    .onEnded { value in
                        guard fitted.width > 1, fitted.height > 1 else { return }
                        if focusedNoteID != nil {
                            focusedNoteID = nil
                            return
                        }
                        guard fitted.contains(value.startLocation) else { return }
                        let start = clamp(value.startLocation, to: fitted)
                        let end = clamp(value.location, to: fitted)
                        if tool == .pin {
                            let item = MobileImageAnnotationItem(
                                index: annotations.count + 1,
                                kind: .pin(
                                    x: Double((end.x - fitted.minX) / fitted.width),
                                    y: Double((end.y - fitted.minY) / fitted.height)
                                )
                            )
                            annotations.append(item)
                            selectedID = item.id
                            MobileHaptics.light()
                        } else {
                            let rect = CGRect(
                                x: min(start.x, end.x),
                                y: min(start.y, end.y),
                                width: abs(end.x - start.x),
                                height: abs(end.y - start.y)
                            )
                            guard rect.width >= 12, rect.height >= 12 else {
                                MobileHaptics.warning()
                                return
                            }
                            let item = MobileImageAnnotationItem(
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
                            MobileHaptics.light()
                        }
                    }
            )
        }
    }

    @ViewBuilder
    private func annotationOverlay(_ item: MobileImageAnnotationItem, in fitted: CGRect) -> some View {
        let isSelected = selectedID == item.id
        switch item.kind {
        case let .pin(nx, ny):
            badge(item.index, highlighted: isSelected)
                .position(
                    x: fitted.minX + CGFloat(nx) * fitted.width,
                    y: fitted.minY + CGFloat(ny) * fitted.height
                )
                .allowsHitTesting(false)
        case let .box(nx, ny, nw, nh):
            let rect = CGRect(
                x: fitted.minX + CGFloat(nx) * fitted.width,
                y: fitted.minY + CGFloat(ny) * fitted.height,
                width: CGFloat(nw) * fitted.width,
                height: CGFloat(nh) * fitted.height
            )
            let badgeRadius: CGFloat = 11
            let clampedBadgeX = min(max(rect.minX, fitted.minX + badgeRadius), fitted.maxX - badgeRadius)
            let clampedBadgeY = min(max(rect.minY, fitted.minY + badgeRadius), fitted.maxY - badgeRadius)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Theme.danger.opacity(isSelected ? 0.22 : 0.12))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.danger, lineWidth: 2))
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                badge(item.index, highlighted: isSelected)
                    .position(x: clampedBadgeX, y: clampedBadgeY)
            }
            .allowsHitTesting(false)
        }
    }

    private func badge(_ number: Int, highlighted: Bool) -> some View {
        Text("\(number)")
            .font(.system(size: 11, weight: .bold).monospacedDigit())
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(Circle().fill(Theme.danger))
            .overlay(Circle().stroke(highlighted ? Theme.warning : Color.white, lineWidth: 2))
    }

    private var notesList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 10) {
                    if annotations.isEmpty {
                        Text(
                            tool == .pin
                                ? String(localized: "Tap the image to drop numbered pins.")
                                : String(localized: "Drag on the image to draw numbered boxes.")
                        )
                        .font(.footnote)
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.top, 24)
                    } else {
                        ForEach($annotations) { $item in
                            HStack(spacing: 10) {
                                Text("#\(item.index)")
                                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(Theme.danger))
                                TextField("Add note for #\(item.index)…", text: $item.note)
                                    .font(.system(size: 13))
                                    .foregroundStyle(Theme.textPrimary)
                                    .focused($focusedNoteID, equals: item.id)
                                Button {
                                    let targetID = item.id
                                    annotations.removeAll { $0.id == targetID }
                                    if selectedID == targetID { selectedID = nil }
                                    if focusedNoteID == targetID { focusedNoteID = nil }
                                    renumber()
                                    MobileHaptics.light()
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundStyle(Theme.textTertiary)
                                }
                                .accessibilityLabel(Text("Delete"))
                            }
                            .padding(10)
                            .background(Theme.surface)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .stroke(selectedID == item.id ? Theme.accent : Theme.border)
                            )
                            .id(item.id)
                            .onTapGesture { selectedID = item.id }
                        }
                    }
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: annotations.count) { oldCount, newCount in
                if newCount > oldCount, let lastID = annotations.last?.id {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
        }
    }

    private func renumber() {
        for idx in annotations.indices {
            annotations[idx].index = idx + 1
        }
    }

    private func clamp(_ p: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(p.x, rect.minX), rect.maxX),
            y: min(max(p.y, rect.minY), rect.maxY)
        )
    }

    private static func aspectFitRect(imageSize: CGSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              container.width > 0, container.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let availWidth = max(0, container.width - 16)
        let availHeight = max(0, container.height - 16)
        let scale = min(availWidth / imageSize.width, availHeight / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(
            x: (container.width - w) / 2,
            y: (container.height - h) / 2,
            width: w,
            height: h
        )
    }
}
