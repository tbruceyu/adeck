# Selectable Text Must Support Command-C

- Any text intentionally made selectable must copy its current selection with `Command+C`.
- On macOS, preserve AppKit responder-chain routing for `copy:` when using SwiftUI
  `.textSelection(.enabled)`, `NSTextView`, WebKit, or another selectable native view.
- New windows, panels, popovers, sidebars, hosting views, and key-event monitors must not
  swallow `Command+C`. If there is no Edit-menu route, forward the exact shortcut through
  `NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)`.
- A button that copies an entire block may be additive, but it does not replace copying the
  user's selected substring with `Command+C`.
- Keep terminal-configured keybindings intact when no native text responder handles copy.
- Verify by selecting a substring, pressing `Command+C`, and confirming that exact substring
  is written to the pasteboard.
