# macOS Desktop Application Interaction Paradigm

Adeck is a native macOS pro-tool desktop application. Every window, panel,
dialog, sidebar, toolbar, list, and transient overlay MUST meet industry-grade
native macOS desktop standards (Apple Human Interface Guidelines and top-tier
developer tools such as Xcode, Linear, Raycast, Arc, and Ghostty) — never
web-modal shortcuts or single-tab hacks.

This document is the overarching desktop UX standard. Follow it together with
the specialized rules linked in each section.

## 1. Window Archetypes and Ownership Scope

Every UI surface MUST choose the right native macOS archetype before writing
window code (full tab-layering & floating-pinning mechanics:
`.agents/rules/window-scope-and-tab-layering.md`):

- **App-Wide Persistent Window / Dialog** (Update Adeck, Settings, About, Token
  Usage, Adeck Cloud, Bots / Adeck Daemon, standalone History, recovery alerts):
  independent `NSWindow` (`tabbingMode = .disallowed`); never bind via
  `addChildWindow` to a `TerminalWindow`, and yield floating level/Space
  behavior whenever `NSApp.isActive == false`.
- **Secondary Workspace Window** (Diff Review, File Preview, Conflict Resolver,
  Session Preview): standard resizable macOS window with native traffic lights,
  `⌘W` close, layered `Escape`, frame persistence, and multi-display support.
- **Titlebar-Anchored Transient Popover / Picker** (`GlobalStatusPanelController`,
  `VaultSyncTitlebarView`, `WincBranchPicker`, Command Palette): instant-open,
  non-activating (`hidesOnDeactivate = true`), click-outside and `Escape`
  dismiss; never steals permanent window ownership.
- **Single-Tab / Surface Overlay** (inline Find bar, context menu, surface
  paste confirmation): scoped strictly to its owning tab/surface and dismissed
  on tab switch.

## 2. Focus Discipline and Keyboard-First Ergonomics

- **Never steal focus from background events**: Background update checks, agent
  completions, sync ticks, or daemon reconnects must surface via non-intrusive
  chrome (pill, badge, subtle toast, status item) — never yank keyboard focus
  away from an active terminal or editor.
- **Deterministic focus acquisition & restoration**:
  - Opening any search bar, picker, command palette, rename sheet, or dialog
    immediately focuses its primary input (using `.autoFocusOnAppear(...)` /
    `.adeckHUDAutoFocusOnAppear(...)`) and pre-selects existing text when
    renaming.
  - Closing any transient popover, sheet, or dialog returns keyboard focus
    cleanly to the previously active terminal or editor — never leave focus
    stranded.
  - Passive `windowDidBecomeKey` restoration (`Cmd+Tab` / app reactivation)
    preserves active text/Winc/Inspector, non-modal right drawer, and split
    tool-pane focus (`preserveProtectedResponder: true`), whereas any explicit
    tab switch — left-rail click (`WindowTabsModel.select`), keyboard cycling
    (`TerminalController.selectTab`), native tab-bar / Window-menu sibling
    switch (`TabGroupChromeCoordinator.activate`), hibernation sibling switch,
    or tab-close fallback (both MRU and default close order via
    `pendingTabSwitchFocusAfterActiveDetach`) — marks
    `pendingExplicitTabSwitchFocus` and routes through
    `focusTerminalForTabSwitch(in:)` (`preserveProtectedResponder: false`) so
    the visible center terminal receives focus both synchronously and on the
    next runloop turn (while still honoring full-tab overlays, command palette,
    sheets, and active terminal search). Deferred/hibernated tabs with an empty
    `surfaceTree` retain `pendingExplicitTabSwitchFocus` until
    `restoreFocusedSurface(_:)` mounts the surface. `TerminalController.windowDidBecomeKey`
    activates shared chrome before `super.windowDidBecomeKey` runs focus
    restoration, explicit restoration reconciles a stale `focusedSurface` before
    calling `syncFocusToSurfaceTree()`, and `SurfaceView.becomeFirstResponder()`
    gates `focusDidChange(true)` on `window?.isKeyWindow == true` so pre-key
    responder assignment never emits a spurious focus pulse or clears unread
    badges prematurely.
- **Respect native macOS keyboard contracts**:
  - `⌘W` closes only the active key window/tab (never quits the app); `⌘,`
    opens Settings; `⌘F` / `⌘G` / `⇧⌘G` drive search; `⌘C`/`⌘V`/`⌘X`/`⌘A`/
    `⌘Z`/`⇧⌘Z` work through the native responder chain without being swallowed
    by global key monitors.
  - `⌘⇧[` / `⌘⇧]` tab cycling MUST work consistently across both live terminal
    surfaces and full-tab non-surface overlays (Visual Agent creation/session
    tabs, AdeckDaemon views, drawers, sidebars) under both Latin and CJK /
    non-Latin IMEs (resolve via `KeyboardLayout.asciiCapableCharacter` and ANSI
    bracket key codes when `charactersIgnoringModifiers` is non-ASCII). Whenever
    an overlay hides the backing `Ghostty.SurfaceView`, resign first responder
    off the hidden surface and gate window-level `performKeyEquivalent` routing
    on visible/uncovered surface focus (`hasActiveVisibleSurfaceResponder`) so
    hidden views never silently swallow shortcuts.
  - When vertical directory auto-grouping is enabled and the left rail is
    expanded, collapsed directory and sub-project groups
    (`TabGroupCollapseStore`) MUST be skipped during previous/next tab cycling
    (`⇧⌘[`/`⇧⌘]`, `⌃Tab`/`⌃⇧Tab`, `selectPreviousTab:`/`selectNextTab:`) and
    ignored by numeric `⌘1…⌘9` / `last_tab` jumps and left-rail shortcut
    badges (`WindowTabsModel.navigationWindowOrders` +
    `TerminalTabNavigation.destination`). If the active tab itself lives inside
    a collapsed group, previous/next cycling steps outward from its full visual
    position to the nearest visible tab; when no other visible tab exists,
    vertical-tab windows stay put without falling back to AppKit's raw
    `NSWindow.selectNextTab`/`selectPreviousTab`.
  - `Return` activates the primary safe action, `⌘↩` submits multi-line
    composers, `↑`/`↓` navigates pickers/lists, and `Tab`/`⇧Tab` traverses
    controls predictably.
  - Layered `Escape` dismisses the deepest open layer first without
    intercepting terminal `Escape` input.
  - Every interactive button, toolbar action, or icon control with a wired
    keyboard shortcut MUST expose that shortcut in its tooltip/hint via
    `ShortcutTooltipFormatter` (`"<Action> (<Shortcut>)"`, resolving Ghostty
    keybinds dynamically so user overrides and unbindings stay honest).
  - Holding `⌘` in the active main `TerminalWindow` reveals in-place keycap
    badges across wired main-window controls (`CommandKeyMonitor.shared` +
    `CommandShortcutHints`: left rail `⌘1…⌘9`, `⇧⌘[ / ]`, `⌥⌘T`, `⌘T`, top
    embedded tool tabs & split panes `⌘[`/`⌘]`, `⌘W`, `⇧⌘⏎`, Agent switch
    `⇧⌘E`, search `⌘F`/`⇧⌘G`/`⌘G`, Git Commit `⌘⏎`, and titlebar Reset Zoom)
    with zero layout shift, plus a passive hit-test-transparent bottom floating
    shortcut bar after a short hold delay (~140 ms, cancelled on early chord
    `keyDown` so quick `⌘C`/`⌘V` strokes never flash it) listing only actions
    currently valid for the active workspace mode.
  - Never display a shortcut hint in a button, menu, or tooltip unless that
    exact shortcut is wired and works in that focus state.

Details: `.agents/rules/secondary-window-escape.md`,
`.agents/rules/selectable-text-copy.md`.

## 3. Native macOS Platform Citizenship

- **Multi-display & geometry safety**: Clamp every window, panel, and popover
  inside the target display's `visibleFrame` (never off-screen or hidden under
  the notch, menu bar, or Dock). Handle display changes, external monitor
  disconnects, and narrow window sizes gracefully with sensible `minSize` /
  `maxSize` bounds so buttons and labels never clip or collide.
- **Full-Screen & Spaces**: Native macOS Full-Screen and Mission Control Spaces
  are first-class. App-wide dialogs and utility panels must work cleanly inside
  full-screen Spaces (`.fullScreenAuxiliary`) without kicking the user out of
  full-screen or leaking into other applications' Spaces when inactive.
- **Clean native window chrome & close affordances**:
  - **Always use native macOS traffic-light close chrome on titled windows and
    dialogs**: Never hide `standardWindowButton(.closeButton)` on a `.titled`
    `NSWindow` just to invent a web-style floating `×` button inside the body
    header. For compact non-resizable dialogs/alerts, keep the native top-left
    `.closeButton` visible and hide only `.miniaturizeButton` and `.zoomButton`.
  - **Never leave a dead empty titlebar band**: When using
    `titleVisibility = .hidden` and `titlebarAppearsTransparent = true`, either
    omit `.fullSizeContentView` with tight header top padding (so content starts
    snugly below the native traffic light) or explicitly align custom header
    content into the top safe area (`.ignoresSafeArea(.container, edges: .top)`)
    without overlapping traffic lights or creating an awkward 40–50pt blank
    margin above the header.
  - **No duplicate close buttons or duplicated titles**: Avoid pairing a native
    `.closeButton` with a redundant top-right `×` button in the same window,
    avoid duplicated native title text + custom header titles, provide
    comfortable draggable header regions that do not break text selection or
    drag-and-drop, and keep traffic-light / sidebar spacing aligned.
  - **Titlebar safe-region truncation (zero overlap with functional controls)**:
    Window titlebar text (`CenteredTerminalTitleLabel` and toolbar titles) must
    dynamically reserve the measured width of all active left and right
    titlebar functional areas (status capsule, sync/toggle buttons, update
    pill, split-zoom indicator, traffic lights, and sidebar toggle) and
    truncate cleanly with an ellipsis (`…`) when space runs out — never
    overlapping controls and never using horizontal constraints
    `>= .windowSizeStayPut` that could force narrow windows wider. Keep Combine
    `@Published` width observers consuming emitted values directly rather than
    reading stale `willSet` state.
  - Custom `×` dismiss buttons are reserved strictly for borderless overlays,
    drawers, inline bars (e.g., Find bar), or transient popovers that do not
    have a macOS window titlebar.
- **Layout & scroll continuity**: Preserve user-resized window frames, sidebar
  widths, split ratios, and scroll positions across refreshes and tab switches.
  Background data refreshes must never unexpectedly reset scroll offset or
  collapse expanded state.

## 4. Direct Manipulation, Pointer Fidelity, and Responsiveness

- **Honest affordances & generous hit targets**: Every clickable row, tab,
  button, or icon uses a full-bounds hit target (`.contentShape(Rectangle())`),
  distinct hover / pressed / selected / focused / disabled visual states, and
  standard macOS cursors. Never show hover states on non-interactive elements
  or hide clickable actions behind pixel-narrow hit targets.
- **Keep the main thread responsive (< 100ms interaction latency)**:
  - Never run synchronous disk scans, `git`/shell subprocesses, SQLite queries,
    or blocking `DispatchSemaphore` network calls on the main thread (see
    `.agents/rules/concurrency-and-logging.md`).
  - For operations exceeding ~150ms, show immediate inline progress or
    optimistic state, and provide cancellation for long-running work.
- **Prefer contextual, non-blocking feedback**: Use inline status indicators,
  subtle toasts, or progress bars for routine actions (copy, refresh, sync,
  save). Reserve modal interruptions strictly for blocking decisions or
  irreversible destructive actions.
- **Complete domain interactions & Winc rendering**: Follow
  `.agents/rules/complete-feature-interactions.md` and
  `.agents/rules/winc-text-rendering.md`.

## 5. State Clarity, Anti-Flicker, and Single Source of Truth

- **Handle all four states on every async surface**:
  - *Loading*: calm, layout-stable indicator.
  - *Empty*: clear explanation and direct next action (never a blank void).
  - *Error*: human-readable cause plus concrete recovery (Retry, Open Settings,
    Copy Error).
  - *Populated*: scannable hierarchy with honest filter scope.
- **Stale-while-revalidate (zero flicker)**: Background refreshes must never
  flash an empty state, blank panel, or spinner over already-loaded data.
  Coalesce/debounce burst updates.
- **Single display per state (no redundant duplicate indicators)**: Within the
  same visual scope (a panel, drawer, popover, card, or parent/child group row),
  display any given runtime state (loading/thinking spinner, running badge,
  connection status, or primary stop/cancel control) in **at most one** clear,
  highest-signal location.
  - Do not stack a spinner on a group header row when the row already displays
    a running count/badge (or when its visible child session rows already show
    individual spinners).
  - Do not duplicate a `"Thinking…"` / loading spinner or Stop button in a
    footer bar when the panel's header and live transcript already communicate
    turn progress and cancellation.
  - When a surface already renders a dedicated live progress line (e.g.,
    `"Running Bash…"`), prefer that specific signal over repeating a generic
    `"Thinking…"` spinner elsewhere in the same view.
- **Single source of truth across every surface**: Live agent status, counts,
  titles, resource metrics, and badges must agree across the Notch, vertical
  tab rail, titlebar, hover cards, detail panels, and CLI output — never show
  contradictory states (for example, a working spinner over an explicit
  `Ready` state).

Details: `.agents/rules/single-source-of-truth-metrics.md`.

## 6. Safety, Reversibility, Accessibility, and Visual Craft

- **Separate safe dismissal from destructive commitment**: Visually and
  spatially separate safe actions ("Cancel", "Close", "Remind Me Later") from
  destructive or permanent actions ("Delete", "Terminate", "Skip This
  Version"). Require confirmation or undo for irreversible data loss, and never
  map `Escape` or accidental `Return` to a destructive action.
- **Preserve user work by default**: Closing, restarting, or updating must
  protect unsaved input and running sessions, and communicate clearly what will
  be saved or resumed.
- **Respect OS accessibility & theming**:
  - Honor `accessibilityDisplayShouldReduceMotion` (stop decorative animations
    and timers cleanly).
  - Support Light, Dark, and `light:…,dark:…` adaptive themes everywhere with
    legible contrast.
  - Ship complete English and Simplified Chinese localization for every
    user-visible string.

Details: `.agents/rules/window-theme-support.md`,
`.agents/rules/localize-all-strings.md`.

## 7. Pre-Ship Desktop UX Review Gate

Before reporting any macOS UI change complete, verify every applicable item:

1. **Window Scope & Layering**: Test tab switching (`⌘1`–`⌘9` / sidebar),
   window/display switching, app switching (`⌘Tab`), native full-screen, and
   closing the tab where the UI was opened.
2. **Focus & Keyboard**: Verify auto-focus on open, focus restoration on close,
   layered `Escape`, `⌘C`/`⌘W`/`⌘F`/arrow navigation, and zero focus-stealing
   from background updates.
3. **Geometry, Window Chrome & Resize**: Verify native top-left close traffic
   light on titled windows/dialogs (never hidden in favor of a floating web `×`
   or accompanied by a dead empty titlebar band), min/max bounds, narrow-window
   layout, no clipped buttons/text, and clamping inside `visibleFrame`.
4. **Main-Thread Smoothness**: Confirm zero synchronous I/O or subprocesses on
   the main thread, zero empty-state flicker during refresh, and preserved
   scroll/layout state.
5. **Pointer & Context Menus**: Verify full hit targets, hover/disabled states,
   and non-empty right-click menus across expanded, compact, and remote states.
6. **Theme, Winc & Localization**: Verify Light, Dark, and conditional themes,
   Winc rendering for code/diff/Markdown, and `.agents/scripts/check-localizations.sh`.
7. **Edge States & Safety**: Verify Loading, Empty, Error, Offline/SSH, and
   safe separation between dismiss and destructive actions.
8. **Cross-Surface Truth & Single-Place State Display**: Verify that status,
   counts, and titles stay consistent across tabs, sidebars, hover cards,
   titlebar, and Notch, and that no single view or parent/child cluster displays
   redundant duplicate loading/thinking spinners or status badges for the same
   state.
