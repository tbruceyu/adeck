import UIKit

/// Native invisible `UITextView` capture responder that drives Live Keyboard Mode
/// for the Orca `WKWebView` terminal. Using a hidden `UITextView` (instead of bare
/// `UIKeyInput`) preserves full iOS CJK IME composition (Chinese Pinyin, Japanese,
/// Korean) and Voice Dictation, while a zero-width sentinel ensures Backspace always
/// fires even on an empty buffer.
final class OrcaTerminalLiveInputView: UITextView, UITextViewDelegate {
    private static let sentinel = "\u{200B}"

    var canSend = false
    var directKeyboardEnabled = true

    var onSendBytes: ((Data) -> Void)?
    var onModifierEncode: ((String) -> Data?)?
    var onEncodeArrow: ((TerminalArrowKey) -> Data)?
    var onEncodeSpecialKey: ((String) -> String)?
    var onPasteText: ((String) -> Void)?
    var onKeyboardStateChanged: ((Bool) -> Void)?

    private var resettingSentinel = false

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 1, height: 1), textContainer: nil)
        backgroundColor = .clear
        textColor = .clear
        tintColor = .clear
        isScrollEnabled = false
        // UIKit disables `isEditable` whenever `isSelectable` is set to false, which
        // prevents the software keyboard from appearing on `becomeFirstResponder()`.
        // Keep both enabled and exclude the view from hit testing via `point(inside:with:)`.
        isSelectable = true
        isEditable = true
        alpha = 0.02
        isAccessibilityElement = false

        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        keyboardAppearance = .dark
        keyboardType = .default
        returnKeyType = .default

        delegate = self
        resetSentinel()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var inputAssistantItem: UITextInputAssistantItem {
        let item = super.inputAssistantItem
        item.leadingBarButtonGroups = []
        item.trailingBarButtonGroups = []
        return item
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        false
    }

    override var canBecomeFirstResponder: Bool {
        directKeyboardEnabled && isEditable
    }

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            resetSentinel()
            onKeyboardStateChanged?(true)
        }
        return ok
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            flushCommittedTextIfNeeded()
            if text != Self.sentinel {
                resetSentinel()
            }
            onKeyboardStateChanged?(false)
        }
        return ok
    }

    override func unmarkText() {
        super.unmarkText()
        // Third-party IMEs (such as Sogou) can commit marked text via `unmarkText()`
        // without changing the underlying string, which may not trigger `textViewDidChange`.
        flushCommittedTextIfNeeded()
    }

    override func deleteBackward() {
        if markedTextRange != nil {
            super.deleteBackward()
            return
        }
        guard canSend else { return }
        onSendBytes?(Data([0x7F]))
        resetSentinel()
    }

    override func paste(_ sender: Any?) {
        guard canSend, let text = UIPasteboard.general.string, !text.isEmpty else { return }
        onPasteText?(text)
    }

    // MARK: - UITextViewDelegate

    func textView(
        _ textView: UITextView,
        shouldChangeTextIn range: NSRange,
        replacementText text: String
    ) -> Bool {
        // Let active IME composition proceed inside the hidden text view until committed.
        if markedTextRange != nil {
            return true
        }
        guard canSend else { return false }

        if text.isEmpty && range.length > 0 {
            onSendBytes?(Data([0x7F]))
            resetSentinel()
            return false
        }

        if text == "\n" {
            let encoded = onEncodeSpecialKey?("\r") ?? "\r"
            onSendBytes?(Data(encoded.utf8))
            resetSentinel()
            return false
        }

        // Only intercept direct single-scalar ASCII/punctuation immediately; allow
        // multi-character/IME inputs to flow through textViewDidChange once committed.
        if text.count == 1, let scalar = text.unicodeScalars.first, scalar.isASCII {
            emitCommittedText(text)
            resetSentinel()
            return false
        }
        return true
    }

    func textViewDidChange(_ textView: UITextView) {
        flushCommittedTextIfNeeded()
    }

    private func flushCommittedTextIfNeeded() {
        guard !resettingSentinel, markedTextRange == nil else { return }
        let current = text ?? ""
        let committed = current.replacingOccurrences(of: Self.sentinel, with: "")
        resetSentinel()
        guard canSend, !committed.isEmpty else { return }
        emitCommittedText(committed)
    }

    private func emitCommittedText(_ text: String) {
        if let modified = onModifierEncode?(text) {
            onSendBytes?(modified)
            return
        }
        let normalized = text.replacingOccurrences(of: "\n", with: "\r")
        onSendBytes?(Data(normalized.utf8))
    }

    private func resetSentinel() {
        resettingSentinel = true
        text = Self.sentinel
        selectedRange = NSRange(location: Self.sentinel.utf16.count, length: 0)
        resettingSentinel = false
    }

    // MARK: - Hardware keyboard support (iPad / external Bluetooth keyboards)

    override var keyCommands: [UIKeyCommand]? {
        var commands: [UIKeyCommand] = [
            makeKey(UIKeyCommand.inputEscape, action: #selector(handleEscape)),
            makeKey(UIKeyCommand.inputUpArrow, action: #selector(handleArrowUp)),
            makeKey(UIKeyCommand.inputDownArrow, action: #selector(handleArrowDown)),
            makeKey(UIKeyCommand.inputLeftArrow, action: #selector(handleArrowLeft)),
            makeKey(UIKeyCommand.inputRightArrow, action: #selector(handleArrowRight)),
            makeKey("\t", modifiers: .shift, action: #selector(handleShiftTab)),
            makeKey("\r", modifiers: .shift, action: #selector(handleShiftEnter)),
            makeKey("\r", modifiers: .alternate, action: #selector(handleAltEnter)),
            makeKey("v", modifiers: .command, action: #selector(handleCmdPaste)),
        ]
        for scalarValue in UInt8(ascii: "a")...UInt8(ascii: "z") {
            let letter = String(UnicodeScalar(scalarValue))
            commands.append(makeKey(letter, modifiers: .control, action: #selector(handleControlKey(_:))))
        }
        return commands
    }

    private func makeKey(
        _ input: String,
        modifiers: UIKeyModifierFlags = [],
        action: Selector
    ) -> UIKeyCommand {
        let cmd = UIKeyCommand(input: input, modifierFlags: modifiers, action: action)
        cmd.wantsPriorityOverSystemBehavior = true
        return cmd
    }

    @objc private func handleEscape() {
        guard canSend else { return }
        onSendBytes?(Data([0x1B]))
    }

    @objc private func handleArrowUp() {
        guard canSend else { return }
        onSendBytes?(onEncodeArrow?(.up) ?? Data("\u{1b}[A".utf8))
    }

    @objc private func handleArrowDown() {
        guard canSend else { return }
        onSendBytes?(onEncodeArrow?(.down) ?? Data("\u{1b}[B".utf8))
    }

    @objc private func handleArrowLeft() {
        guard canSend else { return }
        onSendBytes?(onEncodeArrow?(.left) ?? Data("\u{1b}[D".utf8))
    }

    @objc private func handleArrowRight() {
        guard canSend else { return }
        onSendBytes?(onEncodeArrow?(.right) ?? Data("\u{1b}[C".utf8))
    }

    @objc private func handleShiftTab() {
        guard canSend else { return }
        onSendBytes?(Data("\u{1b}[Z".utf8))
    }

    @objc private func handleShiftEnter() {
        guard canSend else { return }
        let encoded = onEncodeSpecialKey?("\u{1b}[13;2u") ?? "\n"
        onSendBytes?(Data(encoded.utf8))
    }

    @objc private func handleAltEnter() {
        guard canSend else { return }
        let encoded = onEncodeSpecialKey?("\u{1b}[13;3u") ?? "\u{1b}\r"
        onSendBytes?(Data(encoded.utf8))
    }

    @objc private func handleCmdPaste() {
        paste(nil)
    }

    @objc private func handleControlKey(_ command: UIKeyCommand) {
        guard canSend, let scalar = command.input?.lowercased().unicodeScalars.first,
              scalar.value >= 97 && scalar.value <= 122 else { return }
        let ctrlByte = UInt8(scalar.value - 96)
        onSendBytes?(Data([ctrlByte]))
    }
}
