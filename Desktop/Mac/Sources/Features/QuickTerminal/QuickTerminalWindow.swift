import Cocoa

class QuickTerminalWindow: NSPanel {
    // Both of these must be true for windows without decorations to be able to
    // still become key/main and receive events.
    override var canBecomeKey: Bool { return true }
    override var canBecomeMain: Bool { return true }

    override func awakeFromNib() {
        super.awakeFromNib()

        // Note: almost all of this stuff can be done in the nib/xib directly
        // but I prefer to do it programmatically because the properties we
        // care about are less hidden.

        // Add a custom identifier so third party apps can use the Accessibility
        // API to apply special rules to the quick terminal. 
        self.identifier = .init(rawValue: "dev.adeck.mac.quickTerminal")

        // Set the correct AXSubrole of kAXFloatingWindowSubrole (allows
        // AeroSpace to treat the Quick Terminal as a floating window)
        self.setAccessibilitySubrole(.floatingWindow)

        // Keep the Quick Terminal borderless. Its tabs are rendered inside the
        // content view because NSPanel does not reliably show AppKit's native
        // tab bar.
        self.styleMask.remove(.titled)
        self.styleMask.insert(.nonactivatingPanel)
        self.tabbingMode = .disallowed
    }

    /// This is set to the frame prior to setting `contentView`. This is purely a hack to workaround
    /// bugs in older macOS versions (Ventura): https://github.com/ghostty-org/ghostty/pull/8026
    var initialFrame: NSRect?

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        // Upon first adding this Window to its host view, older SwiftUI
        // seems to have a "hiccup" and corrupts the frameRect,
        // sometimes setting the size to zero, sometimes corrupting it.
        // If we find we have cached the "initial" frame, use that instead
        // the propagated one through the framework
        //
        // https://github.com/ghostty-org/ghostty/pull/8026
        super.setFrame(initialFrame ?? frameRect, display: flag)
    }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let result = super.makeFirstResponder(responder)

        // Mirror TerminalWindow: while a native text input (e.g. the search/find field) is
        // the first responder, install the macOS-standard Cmd+X/C/V/A equivalents on the
        // Edit menu so cut/copy/paste/select-all reach the field editor, and restore the
        // config-driven state when the terminal surface regains focus.
        if isKeyWindow {
            (NSApp.delegate as? AppDelegate)?.updateEditMenuForTextInput(firstResponder is NSText)
        }

        return result
    }
}
