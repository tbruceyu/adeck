import Cocoa

/// Proportional sizing policy for AgenticLauncher.
///
/// Anchored to the 750 × 475 pt (30:19) baseline established by Raycast,
/// allowing proportional scaling from 0.8× (600 × 380 pt) up to 1.4×
/// (1050 × 665 pt, ~2× canvas area) while staying within the active display's
/// visible frame so horizontal eye-scan and split previews remain ergonomic.
enum ALPanelSizingPolicy {
    static let defaultSize = NSSize(width: 750, height: 475)
    static let minimumScale: CGFloat = 0.80
    static let maximumScale: CGFloat = 1.40
    static let scaleStep: CGFloat = 0.10
    static let maxScreenWidthFraction: CGFloat = 0.84
    static let maxScreenHeightFraction: CGFloat = 0.82

    static var aspectRatio: CGFloat {
        defaultSize.width / defaultSize.height
    }

    static var minimumSize: NSSize {
        size(forScale: minimumScale)
    }

    static var maximumSize: NSSize {
        size(forScale: maximumScale)
    }

    static func size(forScale scale: CGFloat) -> NSSize {
        NSSize(
            width: (defaultSize.width * scale).rounded(),
            height: (defaultSize.height * scale).rounded()
        )
    }

    /// Maximum proportional scale allowed on `visibleFrame`.
    static func maximumScale(for visibleFrame: NSRect?) -> CGFloat {
        guard let visibleFrame,
              visibleFrame.width.isFinite, visibleFrame.height.isFinite,
              visibleFrame.width > 0, visibleFrame.height > 0 else {
            return maximumScale
        }
        let maxW = min(maximumSize.width, visibleFrame.width * maxScreenWidthFraction)
        let maxH = min(maximumSize.height, visibleFrame.height * maxScreenHeightFraction)
        let fitScale = min(maxW / defaultSize.width, maxH / defaultSize.height)
        return max(min(minimumScale, fitScale), min(maximumScale, fitScale))
    }

    static func maximumSize(for visibleFrame: NSRect?) -> NSSize {
        size(forScale: maximumScale(for: visibleFrame))
    }

    static func minimumScale(for visibleFrame: NSRect?) -> CGFloat {
        min(minimumScale, maximumScale(for: visibleFrame))
    }

    /// Constrains an interactive resize to the locked aspect ratio and screen-aware bounds.
    static func proportionalResize(
        from currentSize: NSSize,
        to proposedSize: NSSize,
        visibleFrame: NSRect?
    ) -> NSSize {
        let widthDelta = abs(proposedSize.width - currentSize.width) / defaultSize.width
        let heightDelta = abs(proposedSize.height - currentSize.height) / defaultSize.height
        let rawScale = widthDelta >= heightDelta
            ? (proposedSize.width / defaultSize.width)
            : (proposedSize.height / defaultSize.height)
        let clampedScale = clampScale(rawScale, visibleFrame: visibleFrame)
        return size(forScale: clampedScale)
    }

    /// Normalizes a persisted frame size to a valid proportional size for the target display.
    static func normalizedSize(for savedSize: NSSize, visibleFrame: NSRect?) -> NSSize {
        guard savedSize.width.isFinite, savedSize.height.isFinite,
              savedSize.width > 0, savedSize.height > 0 else {
            return defaultSize
        }
        let avgScale = ((savedSize.width / defaultSize.width) + (savedSize.height / defaultSize.height)) / 2
        let clampedScale = clampScale(avgScale, visibleFrame: visibleFrame)
        return size(forScale: clampedScale)
    }

    /// Computes a stepped proportional scale frame (+1 grow, -1 shrink, 0 reset)
    /// anchored to the panel's current center and clamped inside `visibleFrame`.
    static func steppedFrame(
        from currentFrame: NSRect,
        direction: Int,
        visibleFrame: NSRect?
    ) -> NSRect {
        let currentScale = currentFrame.width / defaultSize.width
        let targetScale: CGFloat
        if direction == 0 {
            targetScale = 1.0
        } else if direction > 0 {
            let nextStep = (floor((currentScale + 0.001) / scaleStep) + 1) * scaleStep
            targetScale = nextStep
        } else {
            let prevStep = (ceil((currentScale - 0.001) / scaleStep) - 1) * scaleStep
            targetScale = prevStep
        }

        let clampedScale = clampScale(targetScale, visibleFrame: visibleFrame)
        let newSize = size(forScale: clampedScale)
        var origin = NSPoint(
            x: (currentFrame.midX - newSize.width / 2).rounded(),
            y: (currentFrame.midY - newSize.height / 2).rounded()
        )
        if let visibleFrame {
            origin.x = min(max(origin.x, visibleFrame.minX), max(visibleFrame.minX, visibleFrame.maxX - newSize.width))
            origin.y = min(max(origin.y, visibleFrame.minY), max(visibleFrame.minY, visibleFrame.maxY - newSize.height))
        }
        return NSRect(origin: origin, size: newSize)
    }

    private static func clampScale(_ scale: CGFloat, visibleFrame: NSRect?) -> CGFloat {
        let minScale = minimumScale(for: visibleFrame)
        let maxScale = maximumScale(for: visibleFrame)
        return max(minScale, min(maxScale, scale))
    }
}

/// Determines when a pointer press inside the launcher search field falls in
/// empty space (eligible for window dragging) versus over typed text (eligible
/// for caret placement and text selection).
enum ALSearchDragHitPolicy {
    static let textSelectionTrailingSlack: CGFloat = 12
    static let dragStartDistance: CGFloat = 3

    static func isEmptyDragRegion(
        localPointX: CGFloat,
        text: String,
        usedTextMaxX: CGFloat,
        hasShiftModifier: Bool = false,
        clickCount: Int = 1
    ) -> Bool {
        guard !hasShiftModifier, clickCount == 1 else { return false }
        if text.isEmpty {
            return true
        }
        return localPointX > usedTextMaxX + textSelectionTrailingSlack
    }

    static func exceedsDragThreshold(from start: NSPoint, to current: NSPoint) -> Bool {
        hypot(current.x - start.x, current.y - start.y) >= dragStartDistance
    }
}

/// Distinguishes a click from a drag on empty search-bar space so clicking still
/// focuses the search field while dragging smoothly moves the floating panel.
@MainActor
enum ALWindowDragTracker {
    static func trackEmptySpaceDrag(
        initialEvent: NSEvent,
        in window: NSWindow,
        onClickWithoutDrag: () -> Void
    ) {
        let startLocation = initialEvent.locationInWindow
        var didStartDrag = false

        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp],
            timeout: .greatestFiniteMagnitude,
            mode: .eventTracking
        ) { event, stop in
            guard let event else {
                stop.pointee = true
                return
            }
            switch event.type {
            case .leftMouseDragged:
                if ALSearchDragHitPolicy.exceedsDragThreshold(
                    from: startLocation,
                    to: event.locationInWindow
                ) {
                    didStartDrag = true
                    stop.pointee = true
                }
            case .leftMouseUp:
                stop.pointee = true
            default:
                break
            }
        }

        if didStartDrag {
            window.performDrag(with: initialEvent)
        } else {
            onClickWithoutDrag()
        }
    }
}

/// Single-line display and paste normalization policy for the launcher search bar.
enum ALSearchFieldTextPolicy {
    static let ellipsis = "…"

    struct DisplayState: Equatable {
        /// Strictly single-line text shown inside the search field.
        let displayText: String
        /// Preserved raw multi-line query when the input spans multiple non-empty
        /// lines so pressing Return executes the complete script or prompt.
        let preservedMultilineQuery: String?
    }

    static func containsNewline(_ text: String) -> Bool {
        text.rangeOfCharacter(from: .newlines) != nil
    }

    static func displayState(for rawText: String) -> DisplayState {
        guard containsNewline(rawText) else {
            return DisplayState(displayText: rawText, preservedMultilineQuery: nil)
        }

        let nonEmptyLines = rawText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard let firstLine = nonEmptyLines.first else {
            return DisplayState(displayText: "", preservedMultilineQuery: nil)
        }

        guard nonEmptyLines.count > 1 else {
            return DisplayState(displayText: firstLine, preservedMultilineQuery: nil)
        }

        let display: String
        if firstLine.hasSuffix(ellipsis) || firstLine.hasSuffix("...") {
            display = firstLine
        } else {
            display = firstLine + ellipsis
        }
        return DisplayState(displayText: display, preservedMultilineQuery: rawText)
    }
}

/// Resolves clipboard files and raw images (screenshots, copied browser/chat
/// images) into absolute filesystem paths for direct insertion into
/// AgenticLauncher text inputs.
enum ALPastePathResolver {
    static func formatPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        return path.contains(where: \.isWhitespace) ? "\"\(path)\"" : path
    }

    static func formatPaths(_ urls: [URL]) -> String {
        urls.map(formatPath).joined(separator: " ")
    }

    static func pastedAttachmentText(
        from pasteboard: NSPasteboard,
        materializeImage: (Data) -> URL? = { AgentComposerAttachmentStore.materializePastedImage($0) }
    ) -> String? {
        switch AgentComposerAttachmentStore.preferredPastePayload(from: pasteboard) {
        case .promptBundle(let text, let urls, let pngs):
            var resolvedURLs = urls
            for png in pngs {
                if let materialized = materializeImage(png) {
                    resolvedURLs.append(materialized)
                }
            }
            let pathText = resolvedURLs.isEmpty ? "" : formatPaths(resolvedURLs)
            let cleanedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanedText.isEmpty && !pathText.isEmpty {
                return "\(cleanedText) \(pathText)"
            }
            if !pathText.isEmpty { return pathText }
            return cleanedText.isEmpty ? nil : cleanedText
        case .fileURLs(let urls):
            guard !urls.isEmpty else { return nil }
            return formatPaths(urls)
        case .imagePNG(let png):
            guard let url = materializeImage(png) else { return nil }
            return formatPath(url)
        case .plainText:
            return nil
        }
    }

    static func insertionText(
        for pathText: String,
        existingText: String,
        insertionLocationUTF16: Int
    ) -> String {
        let ns = existingText as NSString
        let clamped = min(max(0, insertionLocationUTF16), ns.length)
        guard clamped > 0 else { return pathText }
        let prevChar = ns.substring(with: NSRange(location: clamped - 1, length: 1))
        let needsLeadingSpace = prevChar.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        return needsLeadingSpace ? " \(pathText)" : pathText
    }
}

/// Custom field editor for `ALSearchNSTextField` that preserves native text
/// selection over typed characters while letting clicks-and-drags in the empty
/// area of the search field drag the floating launcher panel, keeps pasted or
/// inserted text strictly single-line, and pastes copied/dropped files and
/// images directly as absolute paths.
final class ALSearchFieldEditor: NSTextView {
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if (item.action == #selector(paste(_:)) || item.action == #selector(pasteAsPlainText(_:))),
           AgentComposerAttachmentStore.canPasteAttachment(from: .general) {
            return true
        }
        return super.validateUserInterfaceItem(item)
    }

    override func paste(_ sender: Any?) {
        if handleSingleLinePaste(from: .general) {
            return
        }
        super.paste(sender)
    }

    override func pasteAsPlainText(_ sender: Any?) {
        if handleSingleLinePaste(from: .general) {
            return
        }
        super.pasteAsPlainText(sender)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if AgentComposerAttachmentStore.canPasteAttachment(from: sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if AgentComposerAttachmentStore.canPasteAttachment(from: sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if let pathText = ALPastePathResolver.pastedAttachmentText(from: sender.draggingPasteboard) {
            let range = selectedRange()
            let insertion = ALPastePathResolver.insertionText(
                for: pathText,
                existingText: string,
                insertionLocationUTF16: range.location
            )
            return handleSingleLineInsertion(insertion, replacementRange: range)
        }
        return super.performDragOperation(sender)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let raw: String?
        if let plain = string as? String {
            raw = plain
        } else if let attributed = string as? NSAttributedString {
            raw = attributed.string
        } else {
            raw = nil
        }
        if let raw, ALSearchFieldTextPolicy.containsNewline(raw) {
            _ = handleSingleLineInsertion(raw, replacementRange: replacementRange)
            return
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    override func insertNewlineIgnoringFieldEditor(_ sender: Any?) {}

    override func insertLineBreak(_ sender: Any?) {}

    override func insertParagraphSeparator(_ sender: Any?) {}

    @discardableResult
    func handleSingleLinePaste(from pasteboard: NSPasteboard) -> Bool {
        if let pathText = ALPastePathResolver.pastedAttachmentText(from: pasteboard) {
            let range = selectedRange()
            let insertion = ALPastePathResolver.insertionText(
                for: pathText,
                existingText: string,
                insertionLocationUTF16: range.location
            )
            return handleSingleLineInsertion(insertion, replacementRange: range)
        }
        guard let raw = pasteboard.string(forType: .string) else { return false }
        return handleSingleLineInsertion(raw, replacementRange: selectedRange())
    }

    @discardableResult
    func handleSingleLineInsertion(_ raw: String, replacementRange: NSRange) -> Bool {
        let targetRange = replacementRange.location == NSNotFound ? selectedRange() : replacementRange
        if ALSearchFieldTextPolicy.containsNewline(raw) {
            if let field = (delegate as AnyObject?) as? ALSearchNSTextField,
               let onNewlineInsert = field.onNewlineInsert {
                onNewlineInsert(raw, targetRange, self)
                return true
            }
            let current = string as NSString
            let clampedLocation = min(max(0, targetRange.location), current.length)
            let clampedLength = min(max(0, targetRange.length), current.length - clampedLocation)
            let clampedRange = NSRange(location: clampedLocation, length: clampedLength)
            let pastedState = ALSearchFieldTextPolicy.displayState(for: raw)
            if pastedState.preservedMultilineQuery == nil {
                super.insertText(pastedState.displayText, replacementRange: clampedRange)
            } else {
                let merged = current.replacingCharacters(in: clampedRange, with: raw)
                let finalState = ALSearchFieldTextPolicy.displayState(for: merged)
                replaceAllDisplayedText(finalState.displayText)
            }
            return true
        }
        super.insertText(raw, replacementRange: targetRange)
        return true
    }

    func replaceAllDisplayedText(_ text: String) {
        let fullRange = NSRange(location: 0, length: (string as NSString).length)
        if shouldChangeText(in: fullRange, replacementString: text) {
            replaceCharacters(in: fullRange, with: text)
            didChangeText()
        } else {
            string = text
        }
        let end = (text as NSString).length
        setSelectedRange(NSRange(location: end, length: 0))
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else {
            super.mouseDown(with: event)
            return
        }
        let localPoint = convert(event.locationInWindow, from: nil)
        let usedTextMaxX: CGFloat
        if string.isEmpty {
            usedTextMaxX = 0
        } else if let layoutManager, let textContainer {
            layoutManager.ensureLayout(for: textContainer)
            usedTextMaxX = textContainerOrigin.x + layoutManager.usedRect(for: textContainer).maxX
        } else {
            usedTextMaxX = bounds.maxX
        }

        guard ALSearchDragHitPolicy.isEmptyDragRegion(
            localPointX: localPoint.x,
            text: string,
            usedTextMaxX: usedTextMaxX,
            hasShiftModifier: event.modifierFlags.contains(.shift),
            clickCount: event.clickCount
        ) else {
            super.mouseDown(with: event)
            return
        }

        ALWindowDragTracker.trackEmptySpaceDrag(initialEvent: event, in: window) { [weak self] in
            guard let self else { return }
            let end = (self.string as NSString).length
            self.setSelectedRange(NSRange(location: end, length: 0))
        }
    }
}

/// Field editor for `ALChatNSTextField` that supports pasting and dropping
/// files or clipboard images as absolute paths while keeping multi-line wrap.
final class ALChatFieldEditor: NSTextView {
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if (item.action == #selector(paste(_:)) || item.action == #selector(pasteAsPlainText(_:))),
           AgentComposerAttachmentStore.canPasteAttachment(from: .general) {
            return true
        }
        return super.validateUserInterfaceItem(item)
    }

    override func paste(_ sender: Any?) {
        if handleAttachmentPaste(from: .general) {
            return
        }
        super.paste(sender)
    }

    override func pasteAsPlainText(_ sender: Any?) {
        if handleAttachmentPaste(from: .general) {
            return
        }
        super.pasteAsPlainText(sender)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if AgentComposerAttachmentStore.canPasteAttachment(from: sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if AgentComposerAttachmentStore.canPasteAttachment(from: sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if handleAttachmentPaste(from: sender.draggingPasteboard) {
            return true
        }
        return super.performDragOperation(sender)
    }

    @discardableResult
    func handleAttachmentPaste(from pasteboard: NSPasteboard) -> Bool {
        guard let pathText = ALPastePathResolver.pastedAttachmentText(from: pasteboard) else {
            return false
        }
        let range = selectedRange()
        let insertion = ALPastePathResolver.insertionText(
            for: pathText,
            existingText: string,
            insertionLocationUTF16: range.location
        )
        super.insertText(insertion, replacementRange: range)
        return true
    }
}

/// Non-activating floating panel used by AgenticLauncher.
///
/// Mirrors `QuickTerminalWindow`: titleless, Space-compatible, and key-capable.
/// Unlike QuickTerminal, the launcher must receive keyboard input for Spotlight-style
/// search, so it can become key and main while remaining non-activating.
final class ALPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    private lazy var searchFieldEditor: ALSearchFieldEditor = {
        let editor = ALSearchFieldEditor(frame: .zero)
        editor.isFieldEditor = true
        editor.isRichText = false
        editor.importsGraphics = false
        editor.isVerticallyResizable = false
        editor.isHorizontallyResizable = true
        editor.textContainer?.widthTracksTextView = false
        editor.textContainer?.heightTracksTextView = false
        editor.textContainer?.maximumNumberOfLines = 1
        editor.textContainer?.lineBreakMode = .byTruncatingTail
        editor.registerForDraggedTypes([
            .fileURL,
            .png,
            .tiff,
            NSPasteboard.PasteboardType("NSFilenamesPboardType"),
        ])
        return editor
    }()

    private lazy var chatFieldEditor: ALChatFieldEditor = {
        let editor = ALChatFieldEditor(frame: .zero)
        editor.isFieldEditor = true
        editor.isRichText = false
        editor.importsGraphics = false
        editor.registerForDraggedTypes([
            .fileURL,
            .png,
            .tiff,
            NSPasteboard.PasteboardType("NSFilenamesPboardType"),
        ])
        return editor
    }()

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )

        identifier = .init(rawValue: "dev.adeck.mac.agenticLauncher")
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        minSize = ALPanelSizingPolicy.minimumSize
        contentMinSize = ALPanelSizingPolicy.minimumSize
        maxSize = ALPanelSizingPolicy.maximumSize
        contentMaxSize = ALPanelSizingPolicy.maximumSize
        aspectRatio = ALPanelSizingPolicy.defaultSize
        setAccessibilitySubrole(.floatingWindow)

        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        // Spotlight-style panels appear and disappear immediately.
        animationBehavior = .none
        isMovableByWindowBackground = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }

    func updateMaxSize(for screen: NSScreen?) {
        let boundedMax = ALPanelSizingPolicy.maximumSize(for: screen?.visibleFrame)
        let boundedMin = ALPanelSizingPolicy.size(forScale: ALPanelSizingPolicy.minimumScale(for: screen?.visibleFrame))
        if minSize != boundedMin {
            minSize = boundedMin
            contentMinSize = boundedMin
        }
        if maxSize != boundedMax {
            maxSize = boundedMax
            contentMaxSize = boundedMax
        }
    }

    override func fieldEditor(_ createFlag: Bool, for object: Any?) -> NSText? {
        if object is ALSearchNSTextField {
            return searchFieldEditor
        }
        if object is ALChatNSTextField {
            return chatFieldEditor
        }
        return super.fieldEditor(createFlag, for: object)
    }
}
