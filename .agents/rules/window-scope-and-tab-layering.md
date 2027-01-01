# macOS Window Scope, Tab Layering, and Floating Pinning

In Adeck (built on Ghostty + AppKit native `NSWindowTabGroup`), **every
terminal tab is its own `TerminalWindow` (`NSWindow`)**. Attaching a dialog or
panel to a `TerminalWindow` via `addChildWindow`, sheets, or single-window
bindings traps that UI inside **one single tab** — switching tabs hides it with
the outgoing tab's `NSWindow`.

Before implementing or modifying any macOS window, dialog, floating panel,
popover, sheet, or overlay, you MUST classify its ownership scope and follow
the corresponding presentation pattern.

## 1. Classify Ownership Scope First

| Scope | Examples | Allowed Presentation Pattern |
| --- | --- | --- |
| **App-Wide Persistent Window / Dialog** | Update Adeck, Settings, About, Token Usage, Adeck Cloud, Bots / Adeck Daemon window, standalone Agent History, QuickPalette, app-level recovery/permission alerts | Independent app-owned `NSWindow` / `NSPanel` (`tabbingMode = .disallowed`). **Never** attach via `host.addChildWindow(...)` to a `TerminalWindow`. |
| **Titlebar-Anchored Transient Popover** | Global Status capsule popover (`GlobalStatusPanelController`), Cloud Vault sync popover (`VaultSyncTitlebarView`), branch picker (`WincBranchPicker`) | Borderless, non-activating transient `NSPanel` (`hidesOnDeactivate = true`) that dismisses immediately on click-outside, `Escape`, app deactivation, or host close; may anchor to the active host window via `addChildWindow` and MUST detach cleanly on dismiss. |
| **Tab-Group / Window-Frame** | Chrome or overlays conceptually belonging to a multi-tab window across all of its tabs | Track `tabGroup` / `selectedWindow` transitions rather than binding to a single tab's `NSWindow`. |
| **Single-Tab / Surface** | Inline Find bar, terminal context menu, clipboard paste confirmation for one surface | May attach to or dismiss with the active tab/surface **only** when switching away from that tab is supposed to hide or dismiss it. |

## 2. Required Pattern for App-Wide Pinned / Floating Dialogs

When an app-wide dialog or utility panel should stay pinned above Adeck (for
example, the Update Adeck dialog):

1. **Never bind to a single tab**:
   - Do **not** call `terminalWindow.addChildWindow(dialogWindow, ordered: .above)`.
   - Set `dialogWindow.tabbingMode = .disallowed` so macOS never absorbs the
     dialog into a terminal tab group when "Prefer tabs when opening documents:
     Always" is enabled.
   - Keep a weak `referenceHostWindow` only for initial centering, screen
     following, appearance mirroring, and background z-order — never as a
     child-window parent.

2. **Pin app-wide while active, yield when inactive**:
   - While `NSApp.isActive == true`:
     - Set `level` to at least `max(referenceHost.level, .floating)` so it stays
       strictly above every Adeck tab and window (including floating-on-top
       terminal windows).
     - Set `collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]` so
       it remains visible above native full-screen Adeck windows and moves
       with active Adeck Spaces.
   - While `NSApp.isActive == false` (user switched to another macOS app):
     - Drop `level` back to `referenceHost?.level ?? .normal` so it **never**
       floats on top of other macOS applications.
     - Drop `.moveToActiveSpace` (keep `[.fullScreenAuxiliary]`) so swiping to
       another app's Space never drags the dialog out of Adeck's Space.
     - Keep it ordered `.above` relative to `referenceHost.windowNumber` so it
       stays above Adeck's own window in the background stack.

3. **Follow tab and window switches seamlessly**:
   - Observe `NSApplication.didBecomeActiveNotification`,
     `NSApplication.didResignActiveNotification`,
     `NSWindow.didBecomeMainNotification`, and
     `NSWindow.didBecomeKeyNotification`.
   - When the user switches tabs inside the same window, keep the dialog
     continuously visible at its current origin (zero hide, zero flicker, zero
     re-centering jump) while updating `effectiveAppearance` and z-order.
   - When the user switches to an Adeck window on a different display, follow
     to that display cleanly.
   - If the reference tab/window is closed or minimized, re-anchor the weak
     reference to another visible Adeck window without closing or hiding the
     app-wide dialog.

## 3. Forbidden Anti-Patterns

- Using `addChildWindow` on a `TerminalWindow` for any app-wide dialog, update
  prompt, or global alert.
- Leaving `level = .floating` or `.moveToActiveSpace` active while
  `NSApp.isActive == false` (bleeding over other apps or Spaces).
- Omitting `tabbingMode = .disallowed` on secondary dialogs/panels.
- Verifying a dialog only on the single tab where it was opened.

## 4. Mandatory Multi-Tab / Multi-App Verification Checklist

Before marking any new or modified window, dialog, or floating panel complete,
verify all five cases:

1. **Tab Switch (`⌘1`–`⌘9` / Vertical Tab Rail)**: App-wide dialogs remain
   continuously visible and pinned on top across every tab without disappearing
   or flickering; single-tab popovers dismiss or stay scoped to their own tab.
2. **Window / Display Switch**: App-wide pinned dialogs stay above all Adeck
   windows and follow across displays when switching to another Adeck window.
3. **App Switch (`⌘Tab`)**: Switching to another macOS app places the other app
   cleanly in front; the dialog neither floats over other apps nor follows into
   another app's Space.
4. **Full-Screen Space**: The dialog renders cleanly above a native full-screen
   Adeck window and stays visible when switching tabs inside full-screen.
5. **Close / Minimize Opening Tab**: Closing or minimizing the tab where an
   app-wide dialog was triggered keeps the dialog alive and actionable.
