import AppKit
import CoreVideo
import IOSurface
import QuartzCore

/// Common lifecycle protocol for embedded Winc AppKit render views so occluded
/// background tabs and hidden windows can deterministically reclaim both GPU
/// `IOSurface` ping-pong buffers and Rust CPU pixel framebuffers (`MALLOC_LARGE`),
/// then restore them synchronously on reveal with zero blank frames.
@MainActor
protocol WincReclaimableRenderView: AnyObject {
    @discardableResult
    func reclaimOffscreenRenderBuffers() -> Bool
    func restoreRenderBuffersIfNeeded()
}

/// Native AppKit view hosting Winc's CPU renderer via double-buffered `IOSurface`
/// presentation and full macOS `NSTextInputClient` (CJK IME) support.
@MainActor
final class WincEditorNSView: NSView, NSTextInputClient, NSUserInterfaceValidations, WincReclaimableRenderView {
    weak var controller: WincEditorController? {
        didSet {
            oldValue?.attachedView = nil
            controller?.attachedView = self
            syncViewportAndTheme()
            renderNow()
        }
    }

    private var surfaces: [IOSurfaceRef] = []
    private var surfaceWidth: Int = 0
    private var surfaceHeight: Int = 0
    private var surfaceIndex: Int = 0

    private var markedTextStorage = ""
    private var caretTimer: Timer?
    private var caretVisible = true
    private var isMouseDragging = false
    private var pointerTrackingArea: NSTrackingArea?
    private var activeCursor: WincEditorCursorKind = .iBeam
    private var pendingContextMenuPoint: CGPoint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.contentsGravity = .topLeft
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        caretTimer?.invalidate()
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            _ = reclaimOffscreenRenderBuffers()
        } else if !isHiddenOrHasHiddenAncestor {
            syncViewportAndTheme()
            renderNow()
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        _ = reclaimOffscreenRenderBuffers()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        restoreRenderBuffersIfNeeded()
        if window?.firstResponder === self {
            startCaretTimer()
        }
    }

    @discardableResult
    func reclaimOffscreenRenderBuffers() -> Bool {
        stopCaretTimer()
        let hadBuffers = !surfaces.isEmpty || layer?.contents != nil || surfaceWidth > 0 || surfaceHeight > 0
        releaseSurfaces()
        controller?.resize(width: 1, height: 1, scale: 1)
        return hadBuffers
    }

    private func hasMatchingSurfaces(forBounds size: CGSize, scale: CGFloat) -> Bool {
        guard !surfaces.isEmpty, layer?.contents != nil else { return false }
        let w = max(Float(size.width), 1.0)
        let h = max(Float(size.height), 1.0)
        let s = min(max(Float(scale), 1.0), 4.0)
        let expectedW = max(Int(UInt32(w * s)), 1)
        let expectedH = max(Int(UInt32(h * s)), 1)
        return surfaceWidth == expectedW && surfaceHeight == expectedH
    }

    func restoreRenderBuffersIfNeeded() {
        guard window != nil, !isHiddenOrHasHiddenAncestor, bounds.width >= 1, bounds.height >= 1 else {
            return
        }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        guard !hasMatchingSurfaces(forBounds: bounds.size, scale: scale) else { return }
        syncViewportAndTheme()
        performRender()
    }

    override func updateLayer() {
        performRender()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let isDark = WincEditorController.effectiveAppearanceIsDark(effectiveAppearance)
        controller?.updateTheme(isDark: isDark)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncViewportAndTheme()
        renderNow()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncViewportAndTheme()
        renderNow()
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

    private func applyCursorIfNeeded() {
        guard let handle = controller?.handle else { return }
        let kind = WincEditorCursorKind(winc_embed_status(handle).cursor_kind)
        if kind != activeCursor {
            activeCursor = kind
            kind.nsCursor.set()
            window?.invalidateCursorRects(for: self)
        }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, let handle = controller?.handle {
            caretVisible = true
            winc_embed_set_focused(handle, true)
            winc_embed_set_caret_visible(handle, true)
            startCaretTimer()
            renderNow()
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            stopCaretTimer()
            if let handle = controller?.handle {
                if !markedTextStorage.isEmpty {
                    markedTextStorage = ""
                    winc_embed_set_preedit(handle, "")
                }
                winc_embed_set_focused(handle, false)
                controller?.refreshStatus()
                renderNow()
            }
        }
        return ok
    }

    private func syncViewportAndTheme() {
        guard let controller else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        layer?.contentsScale = scale
        let isDark = WincEditorController.effectiveAppearanceIsDark(effectiveAppearance)
        controller.updateTheme(isDark: isDark)
        if bounds.width >= 1 && bounds.height >= 1 {
            controller.resize(width: bounds.width, height: bounds.height, scale: scale)
        }
    }

    // MARK: - Rendering (IOSurface Ping-Pong Presentation)

    /// Coalesces back-to-back render requests (e.g. 120Hz mouseMoved, resize bursts,
    /// caret blinks) into a single `updateLayer()` rasterization per display frame.
    func renderNow() {
        guard window != nil, !isHiddenOrHasHiddenAncestor, bounds.width >= 1, bounds.height >= 1 else { return }
        needsDisplay = true
    }

    private func performRender() {
        guard window != nil, !isHiddenOrHasHiddenAncestor, let handle = controller?.handle, let layer else { return }
        guard bounds.width >= 1 && bounds.height >= 1 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        controller?.resize(width: bounds.width, height: bounds.height, scale: scale)

        guard winc_embed_render(handle) else { return }

        var pixelsPtr: UnsafePointer<UInt32>?
        var width: UInt32 = 0
        var height: UInt32 = 0
        guard winc_embed_pixels(handle, &pixelsPtr, &width, &height),
              let src = pixelsPtr,
              width > 0,
              height > 0 else { return }

        let w = Int(width)
        let h = Int(height)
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

    private func releaseSurfaces() {
        layer?.contents = nil
        surfaces.removeAll()
        surfaceWidth = 0
        surfaceHeight = 0
        surfaceIndex = 0
    }

    // MARK: - Caret Blink

    private func startCaretTimer() {
        stopCaretTimer()
        caretTimer = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      let handle = self.controller?.handle,
                      let window = self.window,
                      window.isKeyWindow,
                      window.occlusionState.contains(.visible),
                      !self.isHiddenOrHasHiddenAncestor,
                      window.firstResponder === self else { return }
                self.caretVisible.toggle()
                winc_embed_set_caret_visible(handle, self.caretVisible)
                self.renderNow()
            }
        }
    }

    private func stopCaretTimer() {
        caretTimer?.invalidate()
        caretTimer = nil
    }

    private func resetCaretBlink() {
        caretVisible = true
        if let handle = controller?.handle {
            winc_embed_set_caret_visible(handle, true)
        }
        if window?.firstResponder === self {
            startCaretTimer()
        }
    }

    // MARK: - Mouse & Scroll Events

    override func mouseMoved(with event: NSEvent) {
        guard let handle = controller?.handle else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let cmd = event.modifierFlags.contains(.command)
        let prevCursor = winc_embed_status(handle).cursor_kind
        winc_embed_mouse_move_with_mods(handle, Float(pt.x), Float(pt.y), cmd)
        applyCursorIfNeeded()
        // Re-render for preview hover affordances, gutter fold chevrons, sticky hover, and Cmd+hover links.
        let st = winc_embed_status(handle)
        let shouldRedraw = (st.can_preview && st.preview_mode != WINC_PREVIEW_MODE_SOURCE)
            || cmd
            || st.cursor_kind != prevCursor
            || pt.x < (st.blame_gutter_visible ? 260 : 96)
            || (st.sticky_scroll && pt.y < 96)
        if shouldRedraw {
            renderNow()
        }
    }

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        guard let handle = controller?.handle, let window else { return }
        let screenLoc = NSEvent.mouseLocation
        let winLoc = window.convertPoint(fromScreen: screenLoc)
        let pt = convert(winLoc, from: nil)
        guard bounds.contains(pt) else { return }
        let cmd = event.modifierFlags.contains(.command)
        winc_embed_mouse_move_with_mods(handle, Float(pt.x), Float(pt.y), cmd)
        applyCursorIfNeeded()
        renderNow()
    }

    override func mouseExited(with event: NSEvent) {
        guard let handle = controller?.handle else { return }
        winc_embed_mouse_move_with_mods(handle, -1000, -1000, false)
        renderNow()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let handle = controller?.handle else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let shift = event.modifierFlags.contains(.shift)
        let alt = event.modifierFlags.contains(.option)
        let cmd = event.modifierFlags.contains(.command)
        isMouseDragging = true
        resetCaretBlink()
        winc_embed_mouse_down_with_mods(
            handle,
            Float(pt.x),
            Float(pt.y),
            UInt32(max(event.clickCount, 1)),
            shift,
            alt,
            cmd
        )
        controller?.drainHostActions()
        controller?.refreshStatus()
        applyCursorIfNeeded()
        renderNow()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isMouseDragging, let handle = controller?.handle else { return }
        let pt = convert(event.locationInWindow, from: nil)
        winc_embed_mouse_drag(handle, Float(pt.x), Float(pt.y))
        controller?.refreshStatus()
        renderNow()
    }

    override func mouseUp(with event: NSEvent) {
        guard isMouseDragging, let handle = controller?.handle else { return }
        isMouseDragging = false
        winc_embed_mouse_up(handle)
        controller?.drainHostActions()
        controller?.refreshStatus()
        renderNow()
    }

    override func magnify(with event: NSEvent) {
        guard let controller else { return }
        guard controller.snapshot.previewKind.supportsZoom else {
            super.magnify(with: event)
            return
        }
        let factor = Float(max(0.25, 1.0 + event.magnification))
        controller.zoomBy(factor)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let handle = controller?.handle else { return }
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 28.0
        // AppKit positive scrollingDeltaY moves content downward (i.e. scrolls viewport up),
        // while winc_embed_scroll expects positive dy to scroll downward into later lines.
        let dx = Float(-event.scrollingDeltaX * scale)
        let dy = Float(-event.scrollingDeltaY * scale)
        guard dx != 0 || dy != 0 else { return }
        let zoomMod = event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control)
        winc_embed_scroll_with_mods(handle, dx, dy, zoomMod)
        if zoomMod || controller?.snapshot.previewKind == .pdf {
            controller?.refreshStatus()
        }
        renderNow()
    }

    // MARK: - Keyboard & Command Handling

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard mods.contains(.command),
              let chars = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }

        if mods == .command,
           (chars == "c" || event.keyCode == 8),
           controller?.shouldCopyPreviewImageOnCommandC == true {
            _ = controller?.copyPreviewImage()
            return true
        }

        switch (chars, mods) {
        case ("s", .command):
            saveDocument(nil)
            return true
        case ("z", .command):
            undo(nil)
            return true
        case ("z", [.command, .shift]):
            redo(nil)
            return true
        case ("/", .command):
            runCommand(WINC_CMD_TOGGLE_COMMENT)
            return true
        case ("k", [.command, .shift]):
            runCommand(WINC_CMD_DELETE_LINE)
            return true
        case ("d", .command):
            runCommand(WINC_CMD_ADD_NEXT_OCCURRENCE)
            return true
        case ("l", [.command, .shift]):
            runCommand(WINC_CMD_SELECT_ALL_OCCURRENCES)
            return true
        case ("\\", [.command, .shift]):
            runCommand(WINC_CMD_JUMP_TO_BRACKET)
            return true
        case ("[", [.command, .option]):
            runCommand(WINC_CMD_FOLD)
            return true
        case ("]", [.command, .option]):
            runCommand(WINC_CMD_UNFOLD)
            return true
        case ("f", [.command, .option]):
            if let onReplace = controller?.onReplaceRequested {
                onReplace()
                return true
            }
            return super.performKeyEquivalent(with: event)
        case ("o", [.command, .shift]):
            if let onOutline = controller?.onOutlineRequested {
                onOutline()
                return true
            }
            return super.performKeyEquivalent(with: event)
        case ("c", [.command, .shift]):
            if triggerAddAnnotation(at: nil) {
                return true
            }
            return super.performKeyEquivalent(with: event)
        default:
            return super.performKeyEquivalent(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let handle = controller?.handle else {
            super.keyDown(with: event)
            return
        }

        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let shift = mods.contains(.shift)
        let option = mods.contains(.option)
        let command = mods.contains(.command)
        let control = mods.contains(.control)

        // While IME composition is active, let the input method handle keys first.
        if hasMarkedText() {
            interpretKeyEvents([event])
            return
        }

        // Escape: collapse extra cursors first, then clear selection, otherwise forward.
        if event.keyCode == 53 && mods.isEmpty {
            let status = winc_embed_status(handle)
            if status.cursor_count > 1 {
                runCommand(WINC_CMD_COLLAPSE_CURSORS)
                return
            }
            if status.has_selection {
                winc_embed_clear_selection(handle)
                controller?.refreshStatus()
                renderNow()
                return
            }
            super.keyDown(with: event)
            return
        }

        // Expand / Shrink semantic selection (`⌃⇧⌘→` / `⌃⇧⌘←`).
        if command && control && shift && !option {
            switch event.keyCode {
            case 124:
                runCommand(WINC_CMD_EXPAND_SELECTION)
                return
            case 123:
                runCommand(WINC_CMD_SHRINK_SELECTION)
                return
            default:
                break
            }
        }

        // Add cursor above / below (`⌥⌘↑` / `⌥⌘↓`).
        if command && option && !control && !shift {
            switch event.keyCode {
            case 126:
                runCommand(WINC_CMD_ADD_CURSOR_ABOVE)
                return
            case 125:
                runCommand(WINC_CMD_ADD_CURSOR_BELOW)
                return
            default:
                break
            }
        }

        // Handle command-based shortcuts that weren't caught by performKeyEquivalent.
        if command && !control && !option {
            switch event.keyCode {
            case 123: // Cmd+Left -> line start
                runCommand(WINC_CMD_LINE_START, extend: shift)
                return
            case 124: // Cmd+Right -> line end
                runCommand(WINC_CMD_LINE_END, extend: shift)
                return
            case 126: // Cmd+Up -> doc start
                runCommand(WINC_CMD_DOC_START, extend: shift)
                return
            case 125: // Cmd+Down -> doc end
                runCommand(WINC_CMD_DOC_END, extend: shift)
                return
            case 51: // Cmd+Backspace -> delete to line start
                runCommand(WINC_CMD_DELETE_TO_LINE_START)
                return
            default:
                break
            }
        }

        // Toggle Git Blame (`⌃⌥B`).
        if control && option && !command && !shift && event.keyCode == 11 {
            if let toggleBlame = controller?.onToggleBlameRequested {
                toggleBlame()
                return
            }
        }

        // Option shortcuts: `⌥Z` Word Wrap, `⌥⇧F` Format Document, `⌥↑/↓` Move Lines, `⌥⇧↑/↓` Copy Lines.
        if option && !command && !control {
            if !shift && event.keyCode == 6 { // Option+Z -> toggle word wrap
                if let toggleWrap = controller?.onToggleWordWrapRequested {
                    toggleWrap()
                    return
                }
            }
            if shift && event.keyCode == 3 { // Option+Shift+F -> format document
                if let formatDoc = controller?.onFormatDocumentRequested {
                    formatDoc()
                    return
                }
            }
            switch event.keyCode {
            case 126: // Option+Up / Option+Shift+Up
                runCommand(shift ? WINC_CMD_COPY_LINE_UP : WINC_CMD_MOVE_LINE_UP)
                return
            case 125: // Option+Down / Option+Shift+Down
                runCommand(shift ? WINC_CMD_COPY_LINE_DOWN : WINC_CMD_MOVE_LINE_DOWN)
                return
            default:
                break
            }
        }

        // Emacs / Winc Ctrl bindings common on macOS.
        if control && !command && !option {
            let key = event.charactersIgnoringModifiers?.lowercased()
            switch key {
            case "a":
                runCommand(WINC_CMD_LINE_START, extend: shift)
                return
            case "e":
                runCommand(WINC_CMD_LINE_END, extend: shift)
                return
            case "k":
                runCommand(WINC_CMD_DELETE_TO_LINE_END)
                return
            case "j":
                runCommand(WINC_CMD_JOIN_LINES)
                return
            case "g":
                if let goToLine = controller?.onGoToLineRequested {
                    goToLine()
                    return
                }
            case "m":
                runCommand(WINC_CMD_JUMP_TO_BRACKET)
                return
            default:
                break
            }
        }

        // Non-command navigation & editing keys.
        if !command && !control {
            switch event.keyCode {
            case 123: // Left
                runCommand(WINC_CMD_MOVE_LEFT, extend: shift, word: option)
                return
            case 124: // Right
                runCommand(WINC_CMD_MOVE_RIGHT, extend: shift, word: option)
                return
            case 126: // Up
                runCommand(WINC_CMD_MOVE_UP, extend: shift)
                return
            case 125: // Down
                runCommand(WINC_CMD_MOVE_DOWN, extend: shift)
                return
            case 115: // Home
                runCommand(WINC_CMD_LINE_START, extend: shift)
                return
            case 119: // End
                runCommand(WINC_CMD_LINE_END, extend: shift)
                return
            case 116: // Page Up
                runCommand(WINC_CMD_PAGE_UP, extend: shift)
                return
            case 121: // Page Down
                runCommand(WINC_CMD_PAGE_DOWN, extend: shift)
                return
            case 36, 76: // Return / Keypad Enter
                runCommand(WINC_CMD_NEWLINE)
                return
            case 51: // Backspace
                runCommand(WINC_CMD_BACKSPACE, word: option)
                return
            case 117: // Forward Delete
                runCommand(WINC_CMD_DELETE, word: option)
                return
            case 48: // Tab / Shift+Tab
                runCommand(shift ? WINC_CMD_OUTDENT : WINC_CMD_INDENT)
                return
            default:
                break
            }
        }

        // Forward remaining printable/IME input through AppKit's text input system.
        if !command && !control {
            interpretKeyEvents([event])
        } else {
            super.keyDown(with: event)
        }
    }

    private func runCommand(_ cmd: WincCommand, extend: Bool = false, word: Bool = false) {
        guard let handle = controller?.handle else { return }
        resetCaretBlink()
        winc_embed_command(handle, cmd, extend, word)
        controller?.refreshStatus()
        renderNow()
    }

    // MARK: - Standard AppKit Responder Actions

    @objc func copy(_ sender: Any?) {
        if let handle = controller?.handle,
           let text = controller?.takeOwnedCString(winc_embed_copy_selection(handle)),
           !text.isEmpty {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            return
        }
        if controller?.shouldCopyPreviewImageOnCommandC == true {
            _ = controller?.copyPreviewImage()
        }
    }

    @objc func cut(_ sender: Any?) {
        guard let handle = controller?.handle,
              let text = controller?.takeOwnedCString(winc_embed_cut_selection(handle)),
              !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        resetCaretBlink()
        controller?.refreshStatus()
        renderNow()
    }

    @objc func paste(_ sender: Any?) {
        guard let handle = controller?.handle,
              let text = NSPasteboard.general.string(forType: .string),
              !text.isEmpty else { return }
        resetCaretBlink()
        text.withCString { cText in
            winc_embed_paste(handle, cText)
        }
        controller?.refreshStatus()
        renderNow()
    }

    override func selectAll(_ sender: Any?) {
        runCommand(WINC_CMD_SELECT_ALL)
    }

    @objc func undo(_ sender: Any?) {
        runCommand(WINC_CMD_UNDO)
    }

    @objc func redo(_ sender: Any?) {
        runCommand(WINC_CMD_REDO)
    }

    @objc func saveDocument(_ sender: Any?) {
        _ = controller?.requestSave()
    }

    @objc func toggleLineComment(_ sender: Any?) {
        runCommand(WINC_CMD_TOGGLE_COMMENT)
    }

    @objc func deleteCurrentLine(_ sender: Any?) {
        runCommand(WINC_CMD_DELETE_LINE)
    }

    @objc func findInFile(_ sender: Any?) {
        controller?.onFindRequested?()
    }

    @objc func replaceInFile(_ sender: Any?) {
        controller?.onReplaceRequested?()
    }

    @objc func goToLineFromContextMenu(_ sender: Any?) {
        controller?.onGoToLineRequested?()
    }

    @objc func goToSymbolFromContextMenu(_ sender: Any?) {
        controller?.onOutlineRequested?()
    }

    @objc func formatDocumentFromContextMenu(_ sender: Any?) {
        controller?.onFormatDocumentRequested?()
    }

    @objc func jumpToBracketFromContextMenu(_ sender: Any?) {
        runCommand(WINC_CMD_JUMP_TO_BRACKET)
    }

    @objc func joinLinesFromContextMenu(_ sender: Any?) {
        runCommand(WINC_CMD_JOIN_LINES)
    }

    @objc func uppercaseFromContextMenu(_ sender: Any?) {
        runCommand(WINC_CMD_CASE_UPPER)
    }

    @objc func lowercaseFromContextMenu(_ sender: Any?) {
        runCommand(WINC_CMD_CASE_LOWER)
    }

    @objc func trimTrailingWhitespaceFromContextMenu(_ sender: Any?) {
        runCommand(WINC_CMD_TRIM_TRAILING_WHITESPACE)
    }

    @objc func toggleFoldFromContextMenu(_ sender: Any?) {
        runCommand(WINC_CMD_TOGGLE_FOLD)
    }

    @objc func foldAllFromContextMenu(_ sender: Any?) {
        runCommand(WINC_CMD_FOLD_ALL)
    }

    @objc func unfoldAllFromContextMenu(_ sender: Any?) {
        runCommand(WINC_CMD_UNFOLD_ALL)
    }

    @objc func toggleGitBlameFromContextMenu(_ sender: Any?) {
        controller?.onToggleBlameRequested?()
    }

    @objc func addReviewNoteFromContextMenu(_ sender: Any?) {
        let point = pendingContextMenuPoint
        pendingContextMenuPoint = nil
        _ = triggerAddAnnotation(at: point)
    }

    @objc func toggleReviewInspectorFromContextMenu(_ sender: Any?) {
        pendingContextMenuPoint = nil
        controller?.onToggleReviewInspector?()
    }

    @objc func copyLineReferenceFromContextMenu(_ sender: Any?) {
        let point = pendingContextMenuPoint
        pendingContextMenuPoint = nil
        guard let controller,
              let path = controller.contextFilePath,
              !path.isEmpty,
              let anchor = controller.makeAnnotationAnchor(at: point) else { return }
        let reference = WincEditorLineRangeResolver.lineReference(
            filePath: path,
            startLine: anchor.startLine,
            endLine: anchor.endLine
        )
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(reference, forType: .string)
        controller.onCopiedLineReference?(reference)
    }

    @objc func copyAbsolutePathFromContextMenu(_ sender: Any?) {
        pendingContextMenuPoint = nil
        guard let controller,
              let path = controller.contextAbsoluteFileURL?.path(percentEncoded: false)
                ?? controller.contextFilePath,
              !path.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(path, forType: .string)
        controller.onCopiedLineReference?(path)
    }

    @objc func copyRelativePathFromContextMenu(_ sender: Any?) {
        pendingContextMenuPoint = nil
        guard let controller, let path = controller.contextFilePath, !path.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(path, forType: .string)
        controller.onCopiedLineReference?(path)
    }

    @objc func revealInFinderFromContextMenu(_ sender: Any?) {
        pendingContextMenuPoint = nil
        guard let url = controller?.contextAbsoluteFileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc func openWithSystemAppFromContextMenu(_ sender: Any?) {
        pendingContextMenuPoint = nil
        if let onOpen = controller?.onOpenWithSystemApp {
            onOpen()
        } else if let url = controller?.contextAbsoluteFileURL {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func reloadFromDiskFromContextMenu(_ sender: Any?) {
        pendingContextMenuPoint = nil
        controller?.onReloadFromDisk?()
    }

    @objc func copyPreviewImageFromContextMenu(_ sender: Any?) {
        pendingContextMenuPoint = nil
        _ = controller?.copyPreviewImage()
    }

    @objc func zoomInFromContextMenu(_ sender: Any?) {
        controller?.zoomBy(1.25)
    }

    @objc func zoomOutFromContextMenu(_ sender: Any?) {
        controller?.zoomBy(0.8)
    }

    @objc func zoomFitFromContextMenu(_ sender: Any?) {
        controller?.zoomFit()
    }

    @objc func zoomActualFromContextMenu(_ sender: Any?) {
        controller?.zoomActual()
    }

    @objc func sendSelectionToAgentFromContextMenu(_ sender: NSMenuItem) {
        let point = pendingContextMenuPoint
        pendingContextMenuPoint = nil
        guard let controller else { return }
        let path = controller.contextFilePath
            ?? controller.contextAbsoluteFileURL?.path(percentEncoded: false)
            ?? ""
        guard !path.isEmpty else { return }
        let anchor = controller.makeAnnotationAnchor(at: point)
        let lineRange = anchor.flatMap { FileLineRange(startLine: $0.startLine, endLine: $0.endLine) }
        let selectedText = controller.copySelection()
        let prompt = DiffReviewAgentDelivery.formatSelectionPrompt(
            filePath: path,
            lineRange: lineRange,
            selectedText: selectedText
        )

        if let target = sender.representedObject as? DiffReviewAgentTarget {
            if DiffReviewAgentDelivery.send(prompt, to: target) {
                controller.onSentSelectionToAgent?(
                    String(
                        format: String(localized: "Sent to %@"),
                        target.displayName
                    ),
                    false
                )
            } else {
                DiffReviewAgentDelivery.copyToClipboard(prompt)
                controller.onSentSelectionToAgent?(
                    String(localized: "Agent session ended — copied prompt to clipboard"),
                    true
                )
            }
        } else {
            DiffReviewAgentDelivery.copyToClipboard(prompt)
            controller.onCopiedLineReference?(prompt)
        }
    }

    @discardableResult
    private func triggerAddAnnotation(at viewPoint: CGPoint?) -> Bool {
        guard let controller,
              let onAddAnnotation = controller.onAddAnnotation,
              let anchor = controller.makeAnnotationAnchor(at: viewPoint) else {
            return false
        }
        onAddAnnotation(anchor)
        return true
    }

    // MARK: - Context Menu

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let controller, let handle = controller.handle else { return nil }
        let initialSnapshot = controller.snapshot
        guard initialSnapshot.mode != .empty else { return nil }
        // Pure image/PDF/SVG preview views expose media & file actions rather than text editing.
        if (initialSnapshot.previewKind == .image
            || initialSnapshot.previewKind == .pdf
            || (initialSnapshot.previewKind == .svg && initialSnapshot.previewMode == .preview)),
           initialSnapshot.previewMode != .source {
            return makeMediaPreviewContextMenu(
                kind: initialSnapshot.previewKind,
                controller: controller
            )
        }

        window?.makeFirstResponder(self)
        let clickPoint = convert(event.locationInWindow, from: nil)
        pendingContextMenuPoint = clickPoint

        // If nothing is selected yet, move the caret to the right-clicked line so line-based
        // actions (Add Review Note, Toggle Line Comment, Delete Line, Copy Line Reference)
        // target the exact line under the pointer. Keep existing selections intact.
        if !initialSnapshot.hasSelection {
            resetCaretBlink()
            winc_embed_mouse_down(handle, Float(clickPoint.x), Float(clickPoint.y), 1, false)
            winc_embed_mouse_up(handle)
            controller.refreshStatus()
            renderNow()
        } else {
            controller.refreshStatus()
        }

        let snap = controller.snapshot
        let isEditable = !snap.isReadOnly && snap.previewMode != .preview
        let menu = NSMenu()
        menu.autoenablesItems = false

        // Group 1: Review Annotations (top priority)
        let supportsReview = controller.onAddAnnotation != nil || controller.onToggleReviewInspector != nil
        if supportsReview {
            if controller.onAddAnnotation != nil {
                let annotateItem = NSMenuItem(
                    title: String(localized: "Add Review Note…"),
                    action: #selector(addReviewNoteFromContextMenu(_:)),
                    keyEquivalent: "c"
                )
                annotateItem.keyEquivalentModifierMask = [.command, .shift]
                annotateItem.target = self
                annotateItem.image = NSImage(
                    systemSymbolName: "text.bubble",
                    accessibilityDescription: nil
                )
                menu.addItem(annotateItem)
            }
            if let path = controller.contextFilePath ?? controller.contextAbsoluteFileURL?.path(percentEncoded: false),
               !path.isEmpty {
                menu.addItem(makeSendToAgentSubmenuItem(controller: controller))
            }
            if controller.onToggleReviewInspector != nil {
                let inspectorVisible = controller.isReviewInspectorVisible?() ?? false
                let toggleTitle = inspectorVisible
                    ? String(localized: "Hide Review Panel")
                    : String(localized: "Show Review Panel")
                let toggleItem = NSMenuItem(
                    title: toggleTitle,
                    action: #selector(toggleReviewInspectorFromContextMenu(_:)),
                    keyEquivalent: ""
                )
                toggleItem.target = self
                toggleItem.image = NSImage(
                    systemSymbolName: "sidebar.right",
                    accessibilityDescription: nil
                )
                menu.addItem(toggleItem)
            }
            menu.addItem(.separator())
        }

        // Group 2: Standard Editing
        if isEditable {
            let cutItem = NSMenuItem(
                title: String(localized: "Cut"),
                action: #selector(cut(_:)),
                keyEquivalent: "x"
            )
            cutItem.target = self
            cutItem.isEnabled = snap.hasSelection
            menu.addItem(cutItem)
        }

        let copyItem = NSMenuItem(
            title: String(localized: "Copy"),
            action: #selector(copy(_:)),
            keyEquivalent: "c"
        )
        copyItem.target = self
        copyItem.isEnabled = snap.hasSelection
        menu.addItem(copyItem)

        if controller.canCopyPreviewImage {
            let copyImg = NSMenuItem(
                title: String(localized: "Copy Image"),
                action: #selector(copyPreviewImageFromContextMenu(_:)),
                keyEquivalent: ""
            )
            copyImg.target = self
            copyImg.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            menu.addItem(copyImg)
        }

        if isEditable {
            let pasteItem = NSMenuItem(
                title: String(localized: "Paste"),
                action: #selector(paste(_:)),
                keyEquivalent: "v"
            )
            pasteItem.target = self
            pasteItem.isEnabled = NSPasteboard.general.string(forType: .string) != nil
            menu.addItem(pasteItem)
        }

        let selectAllItem = NSMenuItem(
            title: String(localized: "Select All"),
            action: #selector(selectAll(_:)),
            keyEquivalent: "a"
        )
        selectAllItem.target = self
        menu.addItem(selectAllItem)

        // Group 3: Undo / Redo
        if isEditable {
            menu.addItem(.separator())
            let undoItem = NSMenuItem(
                title: String(localized: "Undo"),
                action: #selector(undo(_:)),
                keyEquivalent: "z"
            )
            undoItem.target = self
            menu.addItem(undoItem)

            let redoItem = NSMenuItem(
                title: String(localized: "Redo"),
                action: #selector(redo(_:)),
                keyEquivalent: "z"
            )
            redoItem.keyEquivalentModifierMask = [.command, .shift]
            redoItem.target = self
            menu.addItem(redoItem)
        }

        // Group 4: Code Actions, Find & Save
        let hasCodeGroup = isEditable || controller.onFindRequested != nil || snap.canSave
        if hasCodeGroup {
            menu.addItem(.separator())
            if isEditable {
                let commentItem = NSMenuItem(
                    title: String(localized: "Toggle Line Comment"),
                    action: #selector(toggleLineComment(_:)),
                    keyEquivalent: "/"
                )
                commentItem.target = self
                menu.addItem(commentItem)

                let deleteLineItem = NSMenuItem(
                    title: String(localized: "Delete Line"),
                    action: #selector(deleteCurrentLine(_:)),
                    keyEquivalent: "k"
                )
                deleteLineItem.keyEquivalentModifierMask = [.command, .shift]
                deleteLineItem.target = self
                menu.addItem(deleteLineItem)

                if controller.onFormatDocumentRequested != nil {
                    let formatItem = NSMenuItem(
                        title: String(localized: "Format Document"),
                        action: #selector(formatDocumentFromContextMenu(_:)),
                        keyEquivalent: "f"
                    )
                    formatItem.keyEquivalentModifierMask = [.option, .shift]
                    formatItem.target = self
                    menu.addItem(formatItem)
                }

                // Transform submenu (Uppercase / Lowercase / Join Lines / Trim Trailing Whitespace)
                let transformParent = NSMenuItem(
                    title: String(localized: "Transform"),
                    action: nil,
                    keyEquivalent: ""
                )
                let transformMenu = NSMenu()
                for (title, sel) in [
                    (String(localized: "Make Uppercase"), #selector(uppercaseFromContextMenu(_:))),
                    (String(localized: "Make Lowercase"), #selector(lowercaseFromContextMenu(_:))),
                    (String(localized: "Join Lines"), #selector(joinLinesFromContextMenu(_:))),
                    (String(localized: "Trim Trailing Whitespace"), #selector(trimTrailingWhitespaceFromContextMenu(_:))),
                ] {
                    let sub = NSMenuItem(title: title, action: sel, keyEquivalent: "")
                    sub.target = self
                    transformMenu.addItem(sub)
                }
                transformParent.submenu = transformMenu
                menu.addItem(transformParent)
            }

            // Folding submenu
            if snap.mode == .file {
                let foldParent = NSMenuItem(
                    title: String(localized: "Folding"),
                    action: nil,
                    keyEquivalent: ""
                )
                let foldMenu = NSMenu()
                for (title, sel) in [
                    (String(localized: "Toggle Fold"), #selector(toggleFoldFromContextMenu(_:))),
                    (String(localized: "Fold All"), #selector(foldAllFromContextMenu(_:))),
                    (String(localized: "Unfold All"), #selector(unfoldAllFromContextMenu(_:))),
                ] {
                    let sub = NSMenuItem(title: title, action: sel, keyEquivalent: "")
                    sub.target = self
                    foldMenu.addItem(sub)
                }
                foldParent.submenu = foldMenu
                menu.addItem(foldParent)

                let bracketItem = NSMenuItem(
                    title: String(localized: "Jump to Matching Bracket"),
                    action: #selector(jumpToBracketFromContextMenu(_:)),
                    keyEquivalent: "\\"
                )
                bracketItem.keyEquivalentModifierMask = [.command, .shift]
                bracketItem.target = self
                menu.addItem(bracketItem)
            }

            if controller.onFindRequested != nil {
                let findItem = NSMenuItem(
                    title: String(localized: "Find…"),
                    action: #selector(findInFile(_:)),
                    keyEquivalent: "f"
                )
                findItem.target = self
                menu.addItem(findItem)
            }

            if !snap.isReadOnly, controller.onReplaceRequested != nil {
                let replaceItem = NSMenuItem(
                    title: String(localized: "Find and Replace…"),
                    action: #selector(replaceInFile(_:)),
                    keyEquivalent: "f"
                )
                replaceItem.keyEquivalentModifierMask = [.command, .option]
                replaceItem.target = self
                menu.addItem(replaceItem)
            }

            if controller.onOutlineRequested != nil {
                let outlineItem = NSMenuItem(
                    title: String(localized: "Go to Symbol…"),
                    action: #selector(goToSymbolFromContextMenu(_:)),
                    keyEquivalent: "o"
                )
                outlineItem.keyEquivalentModifierMask = [.command, .shift]
                outlineItem.target = self
                menu.addItem(outlineItem)
            }

            if controller.onGoToLineRequested != nil {
                let gotoItem = NSMenuItem(
                    title: String(localized: "Go to Line…"),
                    action: #selector(goToLineFromContextMenu(_:)),
                    keyEquivalent: "g"
                )
                gotoItem.keyEquivalentModifierMask = [.control]
                gotoItem.target = self
                menu.addItem(gotoItem)
            }

            if snap.mode == .file, controller.onToggleBlameRequested != nil {
                let blameItem = NSMenuItem(
                    title: String(localized: "Git Blame"),
                    action: #selector(toggleGitBlameFromContextMenu(_:)),
                    keyEquivalent: "b"
                )
                blameItem.keyEquivalentModifierMask = [.control, .option]
                blameItem.state = snap.blameGutterVisible ? .on : .off
                blameItem.target = self
                menu.addItem(blameItem)
            }

            if snap.canSave {
                let saveItem = NSMenuItem(
                    title: String(localized: "Save"),
                    action: #selector(saveDocument(_:)),
                    keyEquivalent: "s"
                )
                saveItem.target = self
                saveItem.isEnabled = snap.isDirty
                menu.addItem(saveItem)
            }
        }

        // Group 5: File & Reference Actions
        let absPath = controller.contextAbsoluteFileURL?.path(percentEncoded: false)
        let relPath = controller.contextFilePath
        let hasFileActions = (relPath?.isEmpty == false)
            || (absPath?.isEmpty == false)
            || controller.onReloadFromDisk != nil
        if hasFileActions {
            menu.addItem(.separator())
            if let relPath, !relPath.isEmpty {
                let refItem = NSMenuItem(
                    title: String(localized: "Copy Line Reference"),
                    action: #selector(copyLineReferenceFromContextMenu(_:)),
                    keyEquivalent: ""
                )
                refItem.target = self
                menu.addItem(refItem)
            }
            appendCommonFileMenuItems(to: menu, controller: controller)
        }

        return menu
    }

    private func makeMediaPreviewContextMenu(
        kind: WincEditorPreviewKind,
        controller: WincEditorController
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        if controller.canCopyPreviewImage {
            let copyImg = NSMenuItem(
                title: String(localized: "Copy Image"),
                action: #selector(copyPreviewImageFromContextMenu(_:)),
                keyEquivalent: "c"
            )
            copyImg.target = self
            copyImg.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            menu.addItem(copyImg)
            menu.addItem(.separator())
        }

        let zoomIn = NSMenuItem(
            title: String(localized: "Zoom In"),
            action: #selector(zoomInFromContextMenu(_:)),
            keyEquivalent: ""
        )
        zoomIn.target = self
        menu.addItem(zoomIn)

        let zoomOut = NSMenuItem(
            title: String(localized: "Zoom Out"),
            action: #selector(zoomOutFromContextMenu(_:)),
            keyEquivalent: ""
        )
        zoomOut.target = self
        menu.addItem(zoomOut)

        let zoomFit = NSMenuItem(
            title: String(localized: "Zoom to Fit"),
            action: #selector(zoomFitFromContextMenu(_:)),
            keyEquivalent: ""
        )
        zoomFit.target = self
        menu.addItem(zoomFit)

        let zoomActual = NSMenuItem(
            title: String(localized: "Actual Size (100%)"),
            action: #selector(zoomActualFromContextMenu(_:)),
            keyEquivalent: ""
        )
        zoomActual.target = self
        menu.addItem(zoomActual)

        menu.addItem(.separator())
        appendCommonFileMenuItems(to: menu, controller: controller)
        return menu
    }

    private func makeSendToAgentSubmenuItem(controller: WincEditorController) -> NSMenuItem {
        let parentItem = NSMenuItem(
            title: String(localized: "Send to Agent"),
            action: nil,
            keyEquivalent: ""
        )
        parentItem.image = NSImage(systemSymbolName: "paperplane", accessibilityDescription: nil)
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        let targets = DiffReviewAgentDelivery.availableTargets(
            repositoryRoot: controller.contextRepositoryRoot
        )
        if targets.isEmpty {
            let empty = NSMenuItem(
                title: String(localized: "No live agents detected"),
                action: nil,
                keyEquivalent: ""
            )
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            for target in targets {
                let title = target.matchesRepository ? "★ \(target.displayName)" : target.displayName
                let item = NSMenuItem(
                    title: title,
                    action: #selector(sendSelectionToAgentFromContextMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = target
                submenu.addItem(item)
            }
        }
        submenu.addItem(.separator())
        let copyPrompt = NSMenuItem(
            title: String(localized: "Copy Reference & Selection"),
            action: #selector(sendSelectionToAgentFromContextMenu(_:)),
            keyEquivalent: ""
        )
        copyPrompt.target = self
        copyPrompt.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        submenu.addItem(copyPrompt)

        parentItem.submenu = submenu
        return parentItem
    }

    private func appendCommonFileMenuItems(
        to menu: NSMenu,
        controller: WincEditorController
    ) {
        let absPath = controller.contextAbsoluteFileURL?.path(percentEncoded: false)
        let relPath = controller.contextFilePath

        if let absPath, !absPath.isEmpty {
            let copyPath = NSMenuItem(
                title: String(localized: "Copy Path"),
                action: #selector(copyAbsolutePathFromContextMenu(_:)),
                keyEquivalent: ""
            )
            copyPath.target = self
            menu.addItem(copyPath)
        }

        if let relPath, !relPath.isEmpty, relPath != absPath {
            let copyRel = NSMenuItem(
                title: String(localized: "Copy Relative Path"),
                action: #selector(copyRelativePathFromContextMenu(_:)),
                keyEquivalent: ""
            )
            copyRel.target = self
            menu.addItem(copyRel)
        }

        if controller.contextAbsoluteFileURL != nil {
            menu.addItem(.separator())
            let reveal = NSMenuItem(
                title: String(localized: "Reveal in Finder"),
                action: #selector(revealInFinderFromContextMenu(_:)),
                keyEquivalent: ""
            )
            reveal.target = self
            reveal.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            menu.addItem(reveal)

            let openApp = NSMenuItem(
                title: String(localized: "Open with System App"),
                action: #selector(openWithSystemAppFromContextMenu(_:)),
                keyEquivalent: ""
            )
            openApp.target = self
            openApp.image = NSImage(systemSymbolName: "arrow.up.forward.app", accessibilityDescription: nil)
            menu.addItem(openApp)
        }

        if controller.onReloadFromDisk != nil {
            menu.addItem(.separator())
            let reload = NSMenuItem(
                title: String(localized: "Reload from Disk"),
                action: #selector(reloadFromDiskFromContextMenu(_:)),
                keyEquivalent: "r"
            )
            reload.target = self
            reload.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
            menu.addItem(reload)
        }
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard let snapshot = controller?.snapshot else { return false }
        switch item.action {
        case #selector(copy(_:)):
            return snapshot.hasSelection || (controller?.shouldCopyPreviewImageOnCommandC == true)
        case #selector(cut(_:)):
            return snapshot.hasSelection && !snapshot.isReadOnly
        case #selector(paste(_:)):
            return !snapshot.isReadOnly && NSPasteboard.general.string(forType: .string) != nil
        case #selector(selectAll(_:)):
            return snapshot.mode != .empty
        case #selector(undo(_:)), #selector(redo(_:)):
            return !snapshot.isReadOnly
        case #selector(saveDocument(_:)):
            return snapshot.canSave && snapshot.isDirty
        default:
            return true
        }
    }

    // MARK: - NSTextInputClient (CJK IME & Dead Keys)

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text: String
        if let attributed = string as? NSAttributedString {
            text = attributed.string
        } else if let plain = string as? String {
            text = plain
        } else {
            return
        }

        markedTextStorage = ""
        guard let handle = controller?.handle else { return }
        resetCaretBlink()
        winc_embed_set_preedit(handle, "")
        if !text.isEmpty {
            text.withCString { cText in
                winc_embed_insert_text(handle, cText)
            }
        }
        controller?.refreshStatus()
        renderNow()
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let text: String
        if let attributed = string as? NSAttributedString {
            text = attributed.string
        } else if let plain = string as? String {
            text = plain
        } else {
            text = ""
        }

        markedTextStorage = text
        guard let handle = controller?.handle else { return }
        resetCaretBlink()
        text.withCString { cText in
            winc_embed_set_preedit(handle, cText)
        }
        controller?.refreshStatus()
        renderNow()
    }

    func unmarkText() {
        guard !markedTextStorage.isEmpty else { return }
        markedTextStorage = ""
        if let handle = controller?.handle {
            winc_embed_set_preedit(handle, "")
            controller?.refreshStatus()
            renderNow()
        }
    }

    func selectedRange() -> NSRange {
        NSRange(location: 0, length: 0)
    }

    func markedRange() -> NSRange {
        guard !markedTextStorage.isEmpty else {
            return NSRange(location: NSNotFound, length: 0)
        }
        return NSRange(location: 0, length: (markedTextStorage as NSString).length)
    }

    func hasMarkedText() -> Bool {
        !markedTextStorage.isEmpty
    }

    func attributedSubstring(
        forProposedRange range: NSRange,
        actualRange: NSRangePointer?
    ) -> NSAttributedString? {
        nil
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    func firstRect(
        forCharacterRange range: NSRange,
        actualRange: NSRangePointer?
    ) -> NSRect {
        guard let handle = controller?.handle, let window else {
            return .zero
        }
        let rect = winc_embed_caret_rect(handle)
        let viewRect = NSRect(
            x: CGFloat(rect.x),
            y: CGFloat(rect.y),
            width: max(CGFloat(rect.w), 2),
            height: max(CGFloat(rect.h), 16)
        )
        let windowRect = convert(viewRect, to: nil)
        return window.convertToScreen(windowRect)
    }

    func characterIndex(for point: NSPoint) -> Int {
        0
    }

    override func doCommand(by selector: Selector) {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            runCommand(WINC_CMD_NEWLINE)
        case #selector(NSResponder.deleteBackward(_:)):
            runCommand(WINC_CMD_BACKSPACE)
        case #selector(NSResponder.deleteForward(_:)):
            runCommand(WINC_CMD_DELETE)
        case #selector(NSResponder.cancelOperation(_:)):
            if hasMarkedText() {
                unmarkText()
            } else if let handle = controller?.handle {
                winc_embed_clear_selection(handle)
                controller?.refreshStatus()
                renderNow()
            }
        default:
            break
        }
    }
}
