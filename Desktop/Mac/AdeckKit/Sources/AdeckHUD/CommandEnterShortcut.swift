import AppKit
import SwiftUI

/// Matches `Command+Return` and `Command+Numpad Enter` for sending messages in
/// Agent chat composers without interfering with plain Return (newline),
/// modified shortcuts (e.g. `Shift+Command+Return`), or active IME composition.
public enum CommandEnterShortcut {
    public static let returnKeyCode: UInt16 = 36
    public static let numpadEnterKeyCode: UInt16 = 76

    private static let relevantModifiers: NSEvent.ModifierFlags = [
        .command,
        .control,
        .option,
        .shift,
    ]

    /// Returns `true` when `event` is a `Command+Return` or
    /// `Command+Numpad Enter` key-down event (ignoring Caps Lock / Numeric Pad
    /// flags so numpad Enter and Caps Lock both work).
    public static func matches(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        guard event.keyCode == returnKeyCode || event.keyCode == numpadEnterKeyCode else {
            return false
        }
        return event.modifierFlags.intersection(relevantModifiers) == .command
    }

    /// Returns `true` when the active first responder in `window` is currently
    /// composing uncommitted IME text.
    @MainActor
    public static func hasMarkedText(in window: NSWindow?) -> Bool {
        (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() ?? false
    }

    /// Returns `true` when `event` is `Command+Enter` and `window`'s current
    /// first responder is an editable `NSTextView` without active IME marked text.
    @MainActor
    public static func shouldSubmit(for event: NSEvent, in window: NSWindow?) -> Bool {
        guard matches(event),
              let textView = window?.firstResponder as? NSTextView,
              textView.isEditable,
              !textView.hasMarkedText() else {
            return false
        }
        return true
    }
}

private final class CommandEnterHandlerBox {
    var isEnabled: () -> Bool = { false }
    var action: () -> Void = {}
    var monitor: Any?
}

private struct CommandEnterModifier: ViewModifier {
    let isEnabled: () -> Bool
    let action: () -> Void
    @State private var box = CommandEnterHandlerBox()

    func body(content: Content) -> some View {
        box.isEnabled = isEnabled
        box.action = action
        return content
            .onAppear {
                guard box.monitor == nil else { return }
                let handlerBox = box
                box.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    MainActor.assumeIsolated {
                        guard handlerBox.isEnabled() else { return event }
                        let window = event.window ?? NSApp.keyWindow
                        guard CommandEnterShortcut.shouldSubmit(for: event, in: window) else {
                            return event
                        }
                        handlerBox.action()
                        return nil
                    }
                }
            }
            .onDisappear {
                if let monitor = box.monitor {
                    NSEvent.removeMonitor(monitor)
                    box.monitor = nil
                }
            }
    }
}

public extension View {
    /// Invokes `action` on `Command+Return` or `Command+Numpad Enter` while
    /// `isEnabled()` returns `true` and an editable text input has focus.
    func onCommandEnter(
        isEnabled: @escaping () -> Bool,
        perform action: @escaping () -> Void
    ) -> some View {
        modifier(CommandEnterModifier(isEnabled: isEnabled, action: action))
    }
}
