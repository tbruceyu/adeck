import AppKit
import Carbon

class KeyboardLayout {
    /// Return a string ID of the current keyboard input source.
    static var id: String? {
        if let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
           let sourceIdPointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) {
            let sourceId = unsafeBitCast(sourceIdPointer, to: CFString.self)
            return sourceId as String
        }

        return nil
    }

    /// Translate a hardware key code into the character it produces on the
    /// current ASCII-capable keyboard layout, ignoring modifiers.
    ///
    /// When a non-Latin input method (Chinese, Japanese, Korean, ...) is the
    /// active input source, `NSEvent.characters` and `charactersIgnoringModifiers`
    /// can return non-Latin characters (e.g. the fullwidth brackets `【` `】` for
    /// the `[` `]` keys) or nothing at all. That breaks keybinding and menu
    /// shortcut matching for shortcuts such as `cmd+shift+[`. macOS itself
    /// resolves shortcuts against the underlying ASCII-capable layout that the
    /// input method uses for key translation, so we do the same here.
    ///
    /// Returns nil if the key code does not translate to a character on the
    /// ASCII-capable layout (e.g. arrow keys, function keys).
    static func asciiCapableCharacter(forKeyCode keyCode: UInt16) -> Character? {
        // Prefer the ASCII-capable keyboard layout macOS uses for key
        // translation while an input method is active. Fall back to the
        // current keyboard layout if for some reason that isn't available.
        let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
            ?? TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
        guard let source,
              let layoutDataPtr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else {
            return nil
        }

        let layoutData = unsafeBitCast(layoutDataPtr, to: CFData.self)
        guard let bytes = CFDataGetBytePtr(layoutData) else { return nil }
        let keyLayout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)

        var deadKeyState: UInt32 = 0
        let maxLength = 4
        var chars = [UniChar](repeating: 0, count: maxLength)
        var length = 0
        let status = UCKeyTranslate(
            keyLayout,
            keyCode,
            UInt16(kUCKeyActionDown),
            0, // No modifiers: we want the bare, unshifted character.
            UInt32(LMGetKbdType()),
            OptionBits(1 << kUCKeyTranslateNoDeadKeysBit),
            &deadKeyState,
            maxLength,
            &length,
            &chars
        )

        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: chars, count: length).first
    }

    /// Translate a physical keycode for use as a menu key equivalent.
    ///
    /// AppKit retranslates against the current input source without changing its dead key state.
    ///
    /// - Important: Must be called on the main thread because underlying Text Input Sources APIs are not thread-safe.
    @MainActor static func character(
        for keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags
    ) -> Character? {
        guard
            let event = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: keyCode),
            let result = event.characters(byApplyingModifiers: modifiers),
            result.count == 1
        else { return nil }

        return result.first
    }
}
