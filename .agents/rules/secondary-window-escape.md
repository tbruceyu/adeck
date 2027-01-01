# Secondary Window Design and Escape Behavior

- Hide the native title text on every app-owned secondary window to avoid duplicating the
  in-content header. Keep the standard window controls and draggable title-bar area.
- Every app-owned secondary window, sheet, popover, and transient panel must dismiss with
  an unmodified `Escape`.
- Never apply this behavior to a terminal surface, including Quick Terminal: terminal `Escape`
  input and user-configured keybindings must continue to reach the terminal.
- Dismiss the deepest visible layer first. A menu, popover, detail page, recorder, or other
  nested interaction gets `Escape` before its parent window.
- For approval, confirmation, and question UI, `Escape` means the safest cancel path
  (deny, cancel, or skip). It must never approve, submit, or commit a destructive action.
- Standard app windows should use `EscapeClosableWindow`. Borderless/reusable panels may use
  a scoped key handler or SwiftUI `.onExitCommand` when they need custom hide/collapse logic.
- Scope handlers to the active key window and plain `Escape`; do not swallow modified
  shortcuts or install an app-wide handler that can intercept terminal input.
- Remove local event monitors when their surface closes, and never accumulate duplicate
  monitors across repeated presentations.
- Verify the close button still works, nested layers dismiss in order, and `Escape` typed in
  a terminal remains untouched.
