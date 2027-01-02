import SwiftUI
import UIKit

// MARK: - Selectable Message Attributed Text Builder

/// Converts plain prompts or Markdown replies into a single continuous
/// `NSAttributedString` for native `UITextView` free-range text selection
/// (supporting cross-paragraph, cross-list, and cross-code-block selection
/// with the system Copy / Select All / Look Up / Share edit menu).
enum MessageSelectableTextBuilder {
    static func buildAttributedText(
        rawText: String,
        isMarkdown: Bool,
        baseFontSize: CGFloat = 16
    ) -> NSAttributedString {
        guard !rawText.isEmpty else {
            return NSAttributedString()
        }
        if !isMarkdown {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 5
            paragraph.paragraphSpacing = 10
            return NSAttributedString(
                string: rawText,
                attributes: [
                    .font: UIFont.systemFont(ofSize: baseFontSize),
                    .foregroundColor: UIColor(Theme.textPrimary),
                    .paragraphStyle: paragraph,
                ]
            )
        }

        let blocks = MarkdownRenderCache.shared.blocks(for: rawText)
        guard !blocks.isEmpty else {
            return buildAttributedText(rawText: rawText, isMarkdown: false, baseFontSize: baseFontSize)
        }

        let result = NSMutableAttributedString()
        appendBlocks(blocks, to: result, baseFontSize: baseFontSize)
        if result.length == 0 {
            return buildAttributedText(rawText: rawText, isMarkdown: false, baseFontSize: baseFontSize)
        }
        return result
    }

    /// Picks a compact initial selection range near the vertical position where
    /// the user long-pressed so the `UITextView` scrolls directly to that spot,
    /// displays native cyan selection handles immediately, and keeps both
    /// "Copy" and "Select All" available in the native iOS edit menu on
    /// multi-paragraph messages.
    static func initialSelectionRange(in text: String, relativeY: CGFloat) -> NSRange {
        let nsText = text as NSString
        let totalLength = nsText.length
        guard totalLength > 0 else {
            return NSRange(location: 0, length: 0)
        }

        let paragraphs = nonEmptyLineRanges(in: nsText)
        guard !paragraphs.isEmpty else {
            return NSRange(location: 0, length: 0)
        }

        let clampedY = min(max(Double(relativeY), 0), 1)
        let targetIndex = min(
            max(Int(round(clampedY * Double(paragraphs.count - 1))), 0),
            paragraphs.count - 1
        )
        let candidate = paragraphs[targetIndex]

        // If the entire message is a single short line, select it completely;
        // otherwise keep the initial highlight to a readable clause so the
        // selection handles stay on screen and "Select All" remains offered.
        let maxInitialChars = 96
        if candidate.length <= maxInitialChars {
            return candidate
        }

        let clipped = trimmedClauseRange(in: nsText, within: candidate, maxLength: maxInitialChars)
        return clipped.length > 0 ? clipped : NSRange(location: candidate.location, length: min(maxInitialChars, candidate.length))
    }

    // MARK: - Block Rendering

    private static func appendBlocks(
        _ blocks: [MarkdownBlock],
        to out: NSMutableAttributedString,
        baseFontSize: CGFloat
    ) {
        for block in blocks {
            switch block {
            case .heading(let level, let text):
                appendNewlineIfNeeded(to: out)
                let size: CGFloat = switch level {
                case 1: baseFontSize + 5
                case 2: baseFontSize + 3
                case 3: baseFontSize + 1.5
                default: baseFontSize + 0.5
                }
                let style = NSMutableParagraphStyle()
                style.lineSpacing = 4
                style.paragraphSpacingBefore = out.length > 0 ? 12 : 0
                style.paragraphSpacing = 6
                out.append(inlineAttributed(
                    text,
                    font: .systemFont(ofSize: size, weight: .bold),
                    color: UIColor(Theme.textPrimary),
                    paragraphStyle: style
                ))

            case .paragraph(let text):
                appendNewlineIfNeeded(to: out)
                let style = NSMutableParagraphStyle()
                style.lineSpacing = 5
                style.paragraphSpacing = 10
                out.append(inlineAttributed(
                    text,
                    font: .systemFont(ofSize: baseFontSize),
                    color: UIColor(Theme.textPrimary),
                    paragraphStyle: style
                ))

            case .list(let items):
                for (idx, item) in items.enumerated() {
                    appendNewlineIfNeeded(to: out)
                    let indent = CGFloat(item.indent) * 16
                    let style = NSMutableParagraphStyle()
                    style.lineSpacing = 4
                    style.firstLineHeadIndent = indent
                    style.headIndent = indent + 18
                    style.paragraphSpacing = idx == items.count - 1 ? 10 : 5

                    let prefix: String = switch item.marker {
                    case .bullet: "• "
                    case .numbered(let number): "\(number). "
                    case .checkbox(let checked): checked ? "☑ " : "☐ "
                    }
                    out.append(NSAttributedString(
                        string: prefix,
                        attributes: [
                            .font: UIFont.systemFont(ofSize: baseFontSize, weight: .semibold),
                            .foregroundColor: UIColor(Theme.accent),
                            .paragraphStyle: style,
                        ]
                    ))
                    out.append(inlineAttributed(
                        item.text,
                        font: .systemFont(ofSize: baseFontSize),
                        color: UIColor(Theme.textPrimary),
                        paragraphStyle: style
                    ))
                }

            case .codeBlock(_, let code):
                appendNewlineIfNeeded(to: out)
                let style = NSMutableParagraphStyle()
                style.lineSpacing = 3
                style.firstLineHeadIndent = 10
                style.headIndent = 10
                style.paragraphSpacingBefore = 4
                style.paragraphSpacing = 10
                out.append(NSAttributedString(
                    string: code,
                    attributes: [
                        .font: UIFont.monospacedSystemFont(ofSize: max(13, baseFontSize - 2), weight: .regular),
                        .foregroundColor: UIColor(Theme.codeText),
                        .paragraphStyle: style,
                    ]
                ))

            case .blockquote(let lines):
                for (idx, line) in lines.enumerated() {
                    appendNewlineIfNeeded(to: out)
                    let style = NSMutableParagraphStyle()
                    style.lineSpacing = 4
                    style.firstLineHeadIndent = 12
                    style.headIndent = 12
                    style.paragraphSpacing = idx == lines.count - 1 ? 10 : 4
                    out.append(inlineAttributed(
                        line,
                        font: .systemFont(ofSize: baseFontSize - 0.5),
                        color: UIColor(Theme.textSecondary),
                        paragraphStyle: style
                    ))
                }

            case .table(let headers, let rows):
                let headerStyle = NSMutableParagraphStyle()
                headerStyle.lineSpacing = 4
                headerStyle.paragraphSpacing = 4
                if !headers.isEmpty {
                    appendNewlineIfNeeded(to: out)
                    let headerLine = headers.map { stripInlineMarkdownSyntax($0) }.joined(separator: " | ")
                    out.append(NSAttributedString(
                        string: headerLine,
                        attributes: [
                            .font: UIFont.systemFont(ofSize: baseFontSize - 1, weight: .semibold),
                            .foregroundColor: UIColor(Theme.textPrimary),
                            .paragraphStyle: headerStyle,
                        ]
                    ))
                }
                for (idx, row) in rows.enumerated() {
                    appendNewlineIfNeeded(to: out)
                    let rowStyle = NSMutableParagraphStyle()
                    rowStyle.lineSpacing = 4
                    rowStyle.paragraphSpacing = idx == rows.count - 1 ? 10 : 4
                    let rowLine = row.map { stripInlineMarkdownSyntax($0) }.joined(separator: " | ")
                    out.append(NSAttributedString(
                        string: rowLine,
                        attributes: [
                            .font: UIFont.systemFont(ofSize: baseFontSize - 1),
                            .foregroundColor: UIColor(Theme.textPrimary),
                            .paragraphStyle: rowStyle,
                        ]
                    ))
                }

            case .details(let summary, _, let innerBlocks):
                if !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    appendNewlineIfNeeded(to: out)
                    let style = NSMutableParagraphStyle()
                    style.lineSpacing = 4
                    style.paragraphSpacing = 6
                    out.append(inlineAttributed(
                        summary,
                        font: .systemFont(ofSize: baseFontSize, weight: .semibold),
                        color: UIColor(Theme.textPrimary),
                        paragraphStyle: style
                    ))
                }
                appendBlocks(innerBlocks, to: out, baseFontSize: baseFontSize)

            case .divider:
                appendNewlineIfNeeded(to: out)
                let style = NSMutableParagraphStyle()
                style.paragraphSpacing = 8
                out.append(NSAttributedString(
                    string: "────────",
                    attributes: [
                        .font: UIFont.systemFont(ofSize: baseFontSize - 2),
                        .foregroundColor: UIColor(Theme.textTertiary),
                        .paragraphStyle: style,
                    ]
                ))
            }
        }
    }

    private static func appendNewlineIfNeeded(to out: NSMutableAttributedString) {
        if out.length > 0 {
            out.append(NSAttributedString(string: "\n"))
        }
    }

    private static func inlineAttributed(
        _ raw: String,
        font: UIFont,
        color: UIColor,
        paragraphStyle: NSParagraphStyle
    ) -> NSAttributedString {
        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraphStyle,
        ]
        guard MarkdownRenderCache.mayContainInlineMarkdown(raw),
              let parsed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace,
                failurePolicy: .returnPartiallyParsedIfPossible
            )
        ) else {
            return NSAttributedString(string: raw, attributes: baseAttributes)
        }

        let mutable = NSMutableAttributedString()
        for run in parsed.runs {
            let segment = String(parsed[run.range].characters)
            guard !segment.isEmpty else { continue }
            var attrs = baseAttributes

            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                attrs[.font] = UIFont.monospacedSystemFont(
                    ofSize: max(12.5, font.pointSize - 1.5),
                    weight: .regular
                )
                attrs[.foregroundColor] = UIColor(Theme.codeText)
            } else {
                var traits: UIFontDescriptor.SymbolicTraits = font.fontDescriptor.symbolicTraits
                if intent.contains(.stronglyEmphasized) {
                    traits.insert(.traitBold)
                }
                if intent.contains(.emphasized) {
                    traits.insert(.traitItalic)
                }
                if let descriptor = font.fontDescriptor.withSymbolicTraits(traits) {
                    attrs[.font] = UIFont(descriptor: descriptor, size: font.pointSize)
                }
            }
            if intent.contains(.strikethrough) {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if run.link != nil {
                attrs[.foregroundColor] = UIColor(Theme.linkBlue)
            }
            mutable.append(NSAttributedString(string: segment, attributes: attrs))
        }
        return mutable
    }

    private static func stripInlineMarkdownSyntax(_ raw: String) -> String {
        guard MarkdownRenderCache.mayContainInlineMarkdown(raw),
              let parsed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace,
                failurePolicy: .returnPartiallyParsedIfPossible
            )
        ) else {
            return raw
        }
        return String(parsed.characters)
    }

    private static func nonEmptyLineRanges(in nsText: NSString) -> [NSRange] {
        var ranges: [NSRange] = []
        var cursor = 0
        let total = nsText.length
        while cursor < total {
            let lineRange = nsText.lineRange(for: NSRange(location: cursor, length: 0))
            let trimmed = trimWhitespaceRange(in: nsText, range: lineRange)
            if trimmed.length > 0 {
                ranges.append(trimmed)
            }
            let next = NSMaxRange(lineRange)
            if next <= cursor { break }
            cursor = next
        }
        return ranges
    }

    private static func trimWhitespaceRange(in nsText: NSString, range: NSRange) -> NSRange {
        var start = range.location
        var end = NSMaxRange(range)
        let whitespace = CharacterSet.whitespacesAndNewlines
        while start < end,
              let scalar = UnicodeScalar(nsText.character(at: start)),
              whitespace.contains(scalar) {
            start += 1
        }
        while end > start,
              let scalar = UnicodeScalar(nsText.character(at: end - 1)),
              whitespace.contains(scalar) {
            end -= 1
        }
        return NSRange(location: start, length: max(0, end - start))
    }

    private static func trimmedClauseRange(
        in nsText: NSString,
        within range: NSRange,
        maxLength: Int
    ) -> NSRange {
        let limitEnd = min(NSMaxRange(range), range.location + maxLength)
        let slice = nsText.substring(with: NSRange(location: range.location, length: limitEnd - range.location))
        let breakChars = CharacterSet(charactersIn: "。！？.!?;；，, ")
        var bestBreak: Int?
        var utf16Offset = 0
        for scalar in slice.unicodeScalars {
            let scalarLen = scalar.utf16.count
            utf16Offset += scalarLen
            if utf16Offset >= 12 && breakChars.contains(scalar) {
                bestBreak = utf16Offset
                if "。！？.!?".unicodeScalars.contains(scalar) {
                    break
                }
            }
        }
        if let bestBreak {
            return trimWhitespaceRange(
                in: nsText,
                range: NSRange(location: range.location, length: bestBreak)
            )
        }
        let composed = nsText.rangeOfComposedCharacterSequence(at: max(range.location, limitEnd - 1))
        let end = min(NSMaxRange(range), NSMaxRange(composed))
        return NSRange(location: range.location, length: max(1, end - range.location))
    }
}

// MARK: - In-Place Long-Press Menu (`UIEditMenuInteraction`) & In-Place Text Selection

struct InPlaceSelectionTrigger: Equatable {
    let point: CGPoint
    let relativeY: CGFloat
}

/// Replaces SwiftUI's full-screen blurred `.contextMenu` preview with an in-place
/// native iOS callout menu (`UIEditMenuInteraction`) anchored directly at the
/// long-press location, offering **in-place** "Select Text" (swapping the message
/// inline to a native `UITextView` with cyan handles and the system Copy / Select All
/// / Look Up / Translate / Share menu — no modal sheet) and "Copy All".
struct InPlaceMessageMenuModifier: ViewModifier {
    let copyText: String
    let isMarkdown: Bool
    var fontSize: CGFloat = 15
    var onCopied: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @State private var activeSelection: InPlaceSelectionTrigger?

    func body(content: Content) -> some View {
        Group {
            if let trigger = activeSelection {
                InPlaceMessageSelectionContainer(
                    rawText: copyText,
                    isMarkdown: isMarkdown,
                    fontSize: fontSize,
                    trigger: trigger,
                    colorScheme: colorScheme,
                    onCopied: {
                        onCopied?()
                        exitSelection()
                    },
                    onEndSelection: {
                        exitSelection()
                    }
                )
            } else {
                content
                    .overlay {
                        InPlaceMessageMenuBridge(
                            isEnabled: copyText.hasNonWhitespaceContent,
                            onSelectText: { point, relativeY in
                                activeSelection = InPlaceSelectionTrigger(
                                    point: point,
                                    relativeY: relativeY
                                )
                            },
                            onCopyAll: {
                                UIPasteboard.general.string = copyText
                                MobileHaptics.success()
                                onCopied?()
                            }
                        )
                    }
            }
        }
        .onChange(of: copyText) { _, newValue in
            if !newValue.hasNonWhitespaceContent {
                activeSelection = nil
            }
        }
    }

    private func exitSelection() {
        guard activeSelection != nil else { return }
        activeSelection = nil
    }
}

extension View {
    func inPlaceMessageMenu(
        copyText: String,
        isMarkdown: Bool,
        fontSize: CGFloat = 15,
        onCopied: (() -> Void)? = nil
    ) -> some View {
        modifier(InPlaceMessageMenuModifier(
            copyText: copyText,
            isMarkdown: isMarkdown,
            fontSize: fontSize,
            onCopied: onCopied
        ))
    }
}

private struct InPlaceMessageMenuBridge: UIViewRepresentable {
    let isEnabled: Bool
    let onSelectText: (CGPoint, CGFloat) -> Void
    let onCopyAll: () -> Void

    func makeUIView(context: Context) -> InPlaceMessageMenuAnchorView {
        let view = InPlaceMessageMenuAnchorView()
        view.isEnabled = isEnabled
        view.onSelectText = onSelectText
        view.onCopyAll = onCopyAll
        return view
    }

    func updateUIView(_ uiView: InPlaceMessageMenuAnchorView, context: Context) {
        uiView.isEnabled = isEnabled
        uiView.onSelectText = onSelectText
        uiView.onCopyAll = onCopyAll
    }

    static func dismantleUIView(_ uiView: InPlaceMessageMenuAnchorView, coordinator: ()) {
        uiView.teardown()
    }
}

final class InPlaceMessageMenuAnchorView: UIView,
    UIEditMenuInteractionDelegate,
    UIGestureRecognizerDelegate
{
    static let longPressRecognizerName = "AdeckInPlaceMessageLongPress"

    var isEnabled: Bool = true
    var onSelectText: ((CGPoint, CGFloat) -> Void)?
    var onCopyAll: (() -> Void)?

    private var editMenuInteraction: UIEditMenuInteraction?
    private weak var observedHostView: UIView?
    private var longPressRecognizer: UILongPressGestureRecognizer?
    private var lastTriggerPoint: CGPoint = .zero
    private var lastTriggerRelativeY: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        let interaction = UIEditMenuInteraction(delegate: self)
        addInteraction(interaction)
        self.editMenuInteraction = interaction
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Never intercept touches directly so taps on links, file cards, buttons,
    /// and horizontal code-block scroll views inside the message continue to work
    /// natively; long-presses are observed on the nearest hit-testable ancestor
    /// host view (skipping SwiftUI's `UIViewRepresentable` wrapper, which does
    /// not receive touches when its child returns `false` from `point(inside:)`).
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        false
    }

    override func willMove(toSuperview newSuperview: UIView?) {
        super.willMove(toSuperview: newSuperview)
        detachLongPress()
        editMenuInteraction?.dismissMenu()
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        attachLongPressIfNeeded()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            detachLongPress()
            editMenuInteraction?.dismissMenu()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            attachLongPressIfNeeded()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Fast-path: avoid repeating superview reflection (`String(describing: type(of:))`)
        // on every layout pass once the long-press recognizer is already attached.
        if observedHostView != nil, longPressRecognizer != nil {
            return
        }
        attachLongPressIfNeeded()
    }

    func teardown() {
        detachLongPress()
        editMenuInteraction?.dismissMenu()
        onSelectText = nil
        onCopyAll = nil
    }

    /// Walks up past SwiftUI's `UIViewRepresentable` host wrapper (which only
    /// wraps `self` and returns `nil` during hit-testing when `self.point(inside:)`
    /// is `false`) so the long-press recognizer is installed on the enclosing
    /// `UIHostingContentView` / `_UIHostingView` that actually receives touches.
    private func resolveGestureHostView() -> UIView? {
        var candidate = superview
        while let current = candidate {
            let typeName = String(describing: type(of: current))
            let isRepresentableWrapper = typeName.contains("PlatformViewHost")
                || typeName.contains("RepresentableAdaptor")
                || (current.subviews.count == 1 && current.subviews.first === self)
            if !isRepresentableWrapper {
                return current
            }
            candidate = current.superview
        }
        return superview
    }

    private func attachLongPressIfNeeded() {
        guard let host = resolveGestureHostView() else { return }
        if observedHostView === host, longPressRecognizer != nil {
            return
        }
        detachLongPress()
        let recognizer = UILongPressGestureRecognizer(
            target: self,
            action: #selector(handleLongPress(_:))
        )
        recognizer.name = Self.longPressRecognizerName
        recognizer.minimumPressDuration = 0.36
        recognizer.allowableMovement = 12
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        // Normal taps & scrolls pass through unimpeded; only once the long-press
        // actually begins does UIKit cancel any in-flight tap on an underlying button.
        recognizer.cancelsTouchesInView = true
        recognizer.delegate = self
        host.addGestureRecognizer(recognizer)
        observedHostView = host
        longPressRecognizer = recognizer
    }

    private func detachLongPress() {
        if let recognizer = longPressRecognizer {
            observedHostView?.removeGestureRecognizer(recognizer)
            recognizer.delegate = nil
        }
        longPressRecognizer = nil
        observedHostView = nil
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began, isEnabled, window != nil else { return }
        guard !isEnclosingScrollViewMoving() else { return }

        let point = recognizer.location(in: self)
        guard bounds.contains(point) else { return }

        presentInPlaceMenu(at: point)
    }

    func presentInPlaceMenu(at point: CGPoint) {
        guard isEnabled, window != nil, bounds.contains(point) else { return }
        lastTriggerPoint = point
        lastTriggerRelativeY = bounds.height > 0
            ? min(max(point.y / bounds.height, 0), 1)
            : 0

        MobileHaptics.medium()
        editMenuInteraction?.dismissMenu()
        let config = UIEditMenuConfiguration(identifier: nil, sourcePoint: point)
        editMenuInteraction?.presentEditMenu(with: config)
    }

    private func isEnclosingScrollViewMoving() -> Bool {
        var cursor: UIView? = superview
        while let current = cursor {
            if let scroll = current as? UIScrollView,
               scroll.isDragging || scroll.isDecelerating {
                return true
            }
            cursor = current.superview
        }
        return false
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        guard isEnabled, window != nil else { return false }
        let location = touch.location(in: self)
        return bounds.contains(location)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard isEnabled, window != nil else { return false }
        guard !isEnclosingScrollViewMoving() else { return false }
        let location = gestureRecognizer.location(in: self)
        return bounds.contains(location)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // Prevent enclosing tap-to-dismiss-keyboard recognizers from firing on
        // finger-up after a long-press presents the callout menu, while keeping
        // scroll pan gestures unimpeded.
        if otherGestureRecognizer is UITapGestureRecognizer {
            return false
        }
        return true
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
            let selectText = UIAction(
                title: String(localized: "Select Text"),
                image: UIImage(systemName: "selection.pin.in.out")
            ) { [weak self] _ in
                guard let self else { return }
                MobileHaptics.selection()
                self.onSelectText?(self.lastTriggerPoint, self.lastTriggerRelativeY)
            }
            let copyAll = UIAction(
                title: String(localized: "Copy All"),
                image: UIImage(systemName: "doc.on.doc")
            ) { [weak self] _ in
                self?.onCopyAll?()
            }
            return UIMenu(children: [selectText, copyAll])
        }
    }
}

// MARK: - In-Place Native `UITextView` Selection (Zero Modal Sheet)

struct InPlaceMessageSelectionContainer: View {
    let rawText: String
    let isMarkdown: Bool
    let fontSize: CGFloat
    let trigger: InPlaceSelectionTrigger
    let colorScheme: ColorScheme
    let onCopied: () -> Void
    let onEndSelection: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(String(localized: "Select Text"), systemImage: "selection.pin.in.out")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.accentForeground)
                Spacer(minLength: 4)
                Button(String(localized: "Done")) {
                    MobileHaptics.light()
                    onEndSelection()
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Theme.accentForeground)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(Theme.accent.opacity(0.14))
                .clipShape(Capsule())
                .buttonStyle(.plain)
            }

            InPlaceSelectableTextViewRepresentable(
                rawText: rawText,
                isMarkdown: isMarkdown,
                fontSize: fontSize,
                trigger: trigger,
                colorScheme: colorScheme,
                onCopied: onCopied,
                onEndSelection: onEndSelection
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, isMarkdown ? 10 : 14)
        .padding(.vertical, isMarkdown ? 8 : 10)
        .background(isMarkdown ? Theme.surface.opacity(0.65) : Theme.userBubble)
        .overlay(
            RoundedRectangle(cornerRadius: isMarkdown ? 12 : 18, style: .continuous)
                .stroke(Theme.accent.opacity(0.45), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: isMarkdown ? 12 : 18, style: .continuous))
    }
}

/// Non-scrolling native `UITextView` subclass that lives directly inside the
/// message cell during in-place selection, presents the system Copy / Select All
/// / Look Up / Translate / Share menu immediately, and notifies its host when the
/// user finishes copying or taps outside the message.
final class InPlaceSelectableTextView: UITextView {
    var onDidCopy: (() -> Void)?
    var onDidResign: (() -> Void)?
    var didApplyInitialSelection = false

    override func copy(_ sender: Any?) {
        super.copy(sender)
        MobileHaptics.success()
        onDidCopy?()
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned && didApplyInitialSelection {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isFirstResponder else { return }
                self.onDidResign?()
            }
        }
        return resigned
    }

    /// Computes an initial selection range directly around `triggerPoint` in the
    /// text view's own coordinate space (preferring the enclosing sentence/word),
    /// falling back to `MessageSelectableTextBuilder.initialSelectionRange` when
    /// hit-testing cannot resolve a text position.
    func resolveInitialSelectionRange(
        near triggerPoint: CGPoint,
        fallbackRelativeY: CGFloat
    ) -> NSRange {
        let plain = text ?? ""
        let totalLength = (plain as NSString).length
        guard totalLength > 0 else { return NSRange(location: 0, length: 0) }

        layoutIfNeeded()
        let clampedPoint = CGPoint(
            x: min(max(triggerPoint.x, 0), max(bounds.width - 1, 0)),
            y: min(max(triggerPoint.y, 0), max(bounds.height - 1, 0))
        )
        if let pos = closestPosition(to: clampedPoint) {
            for granularity: UITextGranularity in [.sentence, .word] {
                if let range = tokenizer.rangeEnclosingPosition(
                    pos,
                    with: granularity,
                    inDirection: .layout(.right)
                ) ?? tokenizer.rangeEnclosingPosition(
                    pos,
                    with: granularity,
                    inDirection: .layout(.left)
                ) {
                    let loc = offset(from: beginningOfDocument, to: range.start)
                    let len = offset(from: range.start, to: range.end)
                    if loc >= 0 && len > 0 && loc + len <= totalLength {
                        // Cap overly long sentences so selection handles stay within view.
                        if len <= 96 || granularity == .word {
                            return NSRange(location: loc, length: len)
                        }
                    }
                }
            }
        }
        return MessageSelectableTextBuilder.initialSelectionRange(
            in: plain,
            relativeY: fallbackRelativeY
        )
    }

    /// Triggers `UITextView`'s built-in `UIEditMenuInteraction` right above the
    /// current selection so Copy / Select All / Look Up appear immediately without
    /// requiring a second tap.
    func presentSystemEditMenuForCurrentSelection() {
        guard let selectedTextRange, !selectedTextRange.isEmpty else { return }
        let rect = firstRect(for: selectedTextRange)
        guard !rect.isNull && !rect.isInfinite else { return }
        let anchor = CGPoint(x: rect.midX, y: max(0, rect.minY))
        if let interaction = interactions.compactMap({ $0 as? UIEditMenuInteraction }).first {
            interaction.presentEditMenu(
                with: UIEditMenuConfiguration(identifier: nil, sourcePoint: anchor)
            )
        }
    }
}

private struct InPlaceSelectableTextViewRepresentable: UIViewRepresentable {
    let rawText: String
    let isMarkdown: Bool
    let fontSize: CGFloat
    let trigger: InPlaceSelectionTrigger
    let colorScheme: ColorScheme
    let onCopied: () -> Void
    let onEndSelection: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onEndSelection: onEndSelection)
    }

    func makeUIView(context: Context) -> InPlaceSelectableTextView {
        let textView = InPlaceSelectableTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.tintColor = UIColor(Theme.accent)
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.dataDetectorTypes = []
        textView.adjustsFontForContentSizeCategory = false
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.required, for: .vertical)
        textView.delegate = context.coordinator
        textView.onDidCopy = onCopied
        textView.onDidResign = onEndSelection
        applyContent(to: textView, coordinator: context.coordinator, initialApply: true)
        return textView
    }

    func updateUIView(_ uiView: InPlaceSelectableTextView, context: Context) {
        uiView.tintColor = UIColor(Theme.accent)
        uiView.onDidCopy = onCopied
        uiView.onDidResign = onEndSelection
        context.coordinator.onEndSelection = onEndSelection
        applyContent(to: uiView, coordinator: context.coordinator, initialApply: false)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: InPlaceSelectableTextView,
        context: Context
    ) -> CGSize? {
        let width = proposal.width ?? uiView.bounds.width
        guard width > 1 else { return nil }
        let fitted = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(max(fitted.height, fontSize + 6)))
    }

    private func applyContent(
        to textView: InPlaceSelectableTextView,
        coordinator: Coordinator,
        initialApply: Bool
    ) {
        let signature = "\(rawText.hashValue)::\(isMarkdown)::\(fontSize)::\(colorScheme == .dark)"
        if coordinator.lastContentSignature != signature {
            let previousSelection = textView.selectedRange
            let attributed = MessageSelectableTextBuilder.buildAttributedText(
                rawText: rawText,
                isMarkdown: isMarkdown,
                baseFontSize: fontSize
            )
            textView.attributedText = attributed
            textView.invalidateIntrinsicContentSize()
            coordinator.lastContentSignature = signature
            if !initialApply,
               previousSelection.location + previousSelection.length <= attributed.length {
                textView.selectedRange = previousSelection
            }
        }

        if !coordinator.didScheduleInitialSelection {
            coordinator.didScheduleInitialSelection = true
            let triggerPoint = trigger.point
            let fallbackY = trigger.relativeY
            DispatchQueue.main.async {
                guard textView.window != nil else { return }
                let range = textView.resolveInitialSelectionRange(
                    near: triggerPoint,
                    fallbackRelativeY: fallbackY
                )
                guard range.length > 0 else { return }
                textView.becomeFirstResponder()
                textView.selectedRange = range
                textView.didApplyInitialSelection = true
                textView.presentSystemEditMenuForCurrentSelection()
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var lastContentSignature: String = ""
        var didScheduleInitialSelection = false
        var onEndSelection: () -> Void

        init(onEndSelection: @escaping () -> Void) {
            self.onEndSelection = onEndSelection
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard let selectable = textView as? InPlaceSelectableTextView,
                  selectable.didApplyInitialSelection else { return }
            if textView.selectedRange.length == 0 {
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self, let textView, textView.selectedRange.length == 0 else { return }
                    self.onEndSelection()
                }
            }
        }
    }
}
