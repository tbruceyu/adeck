#if os(macOS)
import AppKit

/// Routes standard macOS text editing shortcuts (`Cmd+C`, `Cmd+X`, `Cmd+V`,
/// `Cmd+A`, `Cmd+Z`, `Shift+Cmd+Z`) to native responders when Ghostty's
/// Edit menu intentionally leaves those key equivalents unbound for terminal
/// surfaces (and inside isolated preview processes or borderless panels that
/// lack a standard Edit menu).
///
/// Terminal surfaces (`Ghostty.SurfaceView`) are never intercepted so their
/// configured Ghostty keybindings always take priority.
enum StandardTextEditingShortcuts {
    enum Action: Equatable {
        case copy
        case cut
        case paste
        case selectAll
        case undo
        case redo

        var selector: Selector? {
            switch self {
            case .copy: #selector(NSText.copy(_:))
            case .cut: #selector(NSText.cut(_:))
            case .paste: #selector(NSText.paste(_:))
            case .selectAll: #selector(NSResponder.selectAll(_:))
            case .undo, .redo: nil
            }
        }
    }

    private static let shortcutModifiers: NSEvent.ModifierFlags = [
        .command,
        .control,
        .option,
        .shift,
    ]

    static func action(for event: NSEvent) -> Action? {
        guard event.type == .keyDown else { return nil }
        let modifiers = event.modifierFlags.intersection(shortcutModifiers)
        guard modifiers == .command || modifiers == [.command, .shift] else {
            return nil
        }
        guard let letter = normalizedShortcutLetter(for: event) else {
            return nil
        }

        if modifiers == .command {
            switch letter {
            case "c": return .copy
            case "x": return .cut
            case "v": return .paste
            case "a": return .selectAll
            case "z": return .undo
            default: return nil
            }
        } else {
            return letter == "z" ? .redo : nil
        }
    }

    /// Dispatch a standard editing shortcut to the active non-terminal responder.
    /// Returns `true` when the event was handled and should be consumed.
    @MainActor
    static func route(_ event: NSEvent, in explicitWindow: NSWindow? = nil) -> Bool {
        guard let action = action(for: event) else { return false }

        let targetWindow = explicitWindow ?? event.window ?? NSApp.keyWindow
        if let surface = targetWindow?.firstResponder as? Ghostty.SurfaceView,
           !surface.isHiddenOrHasHiddenAncestor {
            return false
        }

        if let text = targetWindow?.firstResponder as? NSText {
            return dispatch(action, to: text)
        }

        // Only editable NSText responders intercept Cmd+Z / Shift+Cmd+Z here so
        // window/app-level undo (e.g. reopening a closed tab) keeps working.
        guard let selector = action.selector else { return false }

        let target: AnyObject?
        if explicitWindow == nil || NSApp.keyWindow === explicitWindow {
            target = NSApp.target(forAction: selector, to: nil, from: nil) as AnyObject?
        } else if let responder = explicitWindow?.firstResponder, responder.responds(to: selector) {
            target = responder
        } else {
            target = nil
        }

        guard let target, !(target is Ghostty.SurfaceView) else {
            return false
        }

        if let text = target as? NSText {
            return dispatch(action, to: text)
        }

        return NSApp.sendAction(selector, to: target, from: nil)
    }

    @MainActor
    private static func dispatch(_ action: Action, to text: NSText) -> Bool {
        switch action {
        case .undo:
            guard text.isEditable else { return false }
            if let textView = text as? NSTextView, !textView.allowsUndo {
                return false
            }
            guard let undoManager = text.undoManager else { return false }
            if undoManager.canUndo {
                undoManager.undo()
            }
            return true

        case .redo:
            guard text.isEditable else { return false }
            if let textView = text as? NSTextView, !textView.allowsUndo {
                return false
            }
            guard let undoManager = text.undoManager else { return false }
            if undoManager.canRedo {
                undoManager.redo()
            }
            return true

        case .cut, .paste:
            guard text.isEditable, let selector = action.selector else { return false }
            guard isValidated(selector, on: text) else {
                // Consume invalid Cut/Paste (e.g. Cut on NSSecureTextView or empty
                // selection) so the shortcut never deletes protected text or leaks
                // to another responder.
                return true
            }
            return NSApp.sendAction(selector, to: text, from: nil)

        case .copy, .selectAll:
            guard let selector = action.selector else { return false }
            guard isValidated(selector, on: text) else {
                return text.isEditable
            }
            return NSApp.sendAction(selector, to: text, from: nil)
        }
    }

    @MainActor
    private static func isValidated(_ selector: Selector, on responder: AnyObject) -> Bool {
        guard let validator = responder as? NSUserInterfaceValidations else {
            return true
        }
        let item = NSMenuItem()
        item.action = selector
        return validator.validateUserInterfaceItem(item)
    }

    private static func normalizedShortcutLetter(for event: NSEvent) -> Character? {
        if let reported = event.charactersIgnoringModifiers,
           reported.count == 1,
           let ch = reported.first,
           ch.isASCII,
           ch.isLetter {
            return Character(ch.lowercased())
        }

        if let ascii = KeyboardLayout.asciiCapableCharacter(forKeyCode: event.keyCode),
           ascii.isASCII,
           ascii.isLetter {
            return Character(ascii.lowercased())
        }

        switch event.keyCode {
        case 0: return "a"
        case 6: return "z"
        case 7: return "x"
        case 8: return "c"
        case 9: return "v"
        default: return nil
        }
    }
}

/// Marker protocol for editable text views that handle unmodified `Escape`
/// themselves (e.g. canceling an inline annotation draft) so `EscapeClosableWindow`
/// forwards `Escape` to them instead of immediately closing the whole window.
@MainActor
protocol EscapeConsumingTextView: AnyObject {}

/// A standard app-owned secondary window that closes on an unmodified Escape.
///
/// Handling at the window dispatch layer keeps Escape reliable when selectable
/// AppKit content is the first responder, while app-local event monitors can
/// still consume Escape first for a deeper transient interaction.
final class EscapeClosableWindow: NSWindow {
    /// Optional layered-Escape hook. Return `true` when an inner layer (such as
    /// a search bar, compare mode, or selection mode) consumed Escape so the
    /// window stays open.
    var onHandleEscape: (() -> Bool)?

    /// Optional `Cmd+C` fallback invoked ONLY when no active text or native
    /// view responder handled Copy (e.g. copying an image preview before the
    /// user clicked inside the canvas).
    var onCopyFallback: (() -> Bool)?

    private static let escapeKeyCode: UInt16 = 53
    private static let shortcutModifiers: NSEvent.ModifierFlags = [
        .command,
        .control,
        .option,
        .shift,
    ]

    override init(
        contentRect: NSRect,
        styleMask style: NSWindow.StyleMask,
        backing backingStoreType: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: style,
            backing: backingStoreType,
            defer: flag
        )
        titleVisibility = .hidden
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    static func shouldDismiss(for event: NSEvent) -> Bool {
        event.type == .keyDown
            && event.keyCode == escapeKeyCode
            && event.modifierFlags.intersection(shortcutModifiers).isEmpty
    }

    override func sendEvent(_ event: NSEvent) {
        // These windows host editable inputs and selectable text (including in
        // isolated preview processes without the main app's Edit menu). Route
        // standard editing shortcuts to the responder chain before default
        // dispatch so Cut/Copy/Paste/Select All/Undo/Redo always work.
        if StandardTextEditingShortcuts.route(event, in: self) {
            return
        }

        if StandardTextEditingShortcuts.action(for: event) == .copy,
           !(firstResponder is NSText),
           onCopyFallback?() == true {
            return
        }

        guard Self.shouldDismiss(for: event), attachedSheet == nil else {
            super.sendEvent(event)
            return
        }

        if let textInput = firstResponder as? NSTextInputClient, textInput.hasMarkedText() {
            super.sendEvent(event)
            return
        }

        if let wincView = firstResponder as? WincEditorNSView,
           wincView.controller?.snapshot.hasSelection == true {
            super.sendEvent(event)
            return
        }

        if firstResponder is EscapeConsumingTextView {
            super.sendEvent(event)
            return
        }

        if onHandleEscape?() == true {
            return
        }

        if let sheetParent {
            sheetParent.endSheet(self)
        } else {
            performClose(nil)
        }
    }

    private static let copyKeyCode: UInt16 = 8

    static func shouldRouteCopy(for event: NSEvent) -> Bool {
        event.type == .keyDown
            && event.keyCode == copyKeyCode
            && event.modifierFlags.intersection(shortcutModifiers) == .command
    }
}
#endif
