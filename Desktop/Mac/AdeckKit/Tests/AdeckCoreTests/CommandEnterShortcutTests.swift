import AppKit
import XCTest
@testable import AdeckHUD

final class CommandEnterShortcutTests: XCTestCase {
    private func keyEvent(
        type: NSEvent.EventType = .keyDown,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        characters: String = "\r"
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    func testMatchesCommandReturnAndNumpadEnter() throws {
        XCTAssertTrue(CommandEnterShortcut.matches(try keyEvent(keyCode: 36, modifiers: .command)))
        XCTAssertTrue(CommandEnterShortcut.matches(try keyEvent(keyCode: 36, modifiers: [.command, .capsLock])))
        XCTAssertTrue(CommandEnterShortcut.matches(try keyEvent(
            keyCode: 76,
            modifiers: [.command, .numericPad],
            characters: "\u{03}"
        )))
    }

    func testRejectsPlainReturnOtherModifiersAndKeyUp() throws {
        XCTAssertFalse(CommandEnterShortcut.matches(try keyEvent(keyCode: 36, modifiers: [])))
        XCTAssertFalse(CommandEnterShortcut.matches(try keyEvent(keyCode: 36, modifiers: [.command, .shift])))
        XCTAssertFalse(CommandEnterShortcut.matches(try keyEvent(keyCode: 36, modifiers: [.command, .option])))
        XCTAssertFalse(CommandEnterShortcut.matches(try keyEvent(keyCode: 36, modifiers: [.command, .control])))
        XCTAssertFalse(CommandEnterShortcut.matches(try keyEvent(keyCode: 49, modifiers: .command, characters: " ")))
        XCTAssertFalse(CommandEnterShortcut.matches(try keyEvent(type: .keyUp, keyCode: 36, modifiers: .command)))
    }

    @MainActor
    func testShouldSubmitRequiresEditableTextViewWithoutMarkedText() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let textView = NSTextView(frame: window.contentView?.bounds ?? .zero)
        window.contentView = textView
        XCTAssertTrue(window.makeFirstResponder(textView))

        let cmdReturn = try keyEvent(keyCode: 36, modifiers: .command)
        XCTAssertTrue(CommandEnterShortcut.shouldSubmit(for: cmdReturn, in: window))

        // Uncommitted IME composition must not be submitted prematurely.
        textView.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(textView.hasMarkedText())
        XCTAssertFalse(CommandEnterShortcut.shouldSubmit(for: cmdReturn, in: window))

        textView.unmarkText()
        XCTAssertTrue(CommandEnterShortcut.shouldSubmit(for: cmdReturn, in: window))

        // Read-only selectable text views must not trigger chat submission.
        textView.isEditable = false
        XCTAssertFalse(CommandEnterShortcut.shouldSubmit(for: cmdReturn, in: window))

        // Non-text responders (e.g. window itself) must not trigger chat submission.
        XCTAssertTrue(window.makeFirstResponder(window))
        XCTAssertFalse(CommandEnterShortcut.shouldSubmit(for: cmdReturn, in: window))
    }
}
