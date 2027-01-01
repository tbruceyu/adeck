# Theme Support for All Windows and Panels

Every macOS window, secondary window, floating panel, popover, sheet, drawer,
and isolated preview process in Adeck MUST follow the active configured
terminal theme (`theme` in Ghostty/Adeck config). Never hardcode dark-only
colors, fixed `.darkAqua` appearances, or system-only light/dark assumptions
that ignore the active theme.

## Required Implementation Patterns

1. **In-Process Standard Windows, Sheets, and Popovers** (e.g., Settings,
   About, Git Log, Git Output, Token Usage, Session History):
   - Do **not** hardcode `window.appearance = NSAppearance(named: .darkAqua)`
     or `.preferredColorScheme(.dark)`.
   - Inherit `NSApplication.shared.appearance` (which `AppDelegate.syncAppearance`
     keeps synchronized with the active theme via `NSAppearance(ghosttyConfig:)`:
     light themes -> `.aqua`, dark themes -> `.darkAqua`, `light:…,dark:…`
     conditional themes -> `nil` / macOS system appearance).
   - Use adaptive colors derived from the active configured terminal theme via
     `AdeckTerminalTheme` + `AdeckThemeColorMath` (`CodexThreadPalette`,
     `WincChromePalette`, `WincGitPalette`, and Rust `winc-embed` `Palette` /
     `ConvPalette`) rather than hardcoded pure-black `#171717` or neutral charcoal
     fills, so center Agent/Bot conversation canvases, creation canvases, drawers,
     File Preview, Diff Review, Git Log, and Conflict Resolver windows match the
     active terminal theme background (Option A) across Dark, Light, and custom
     themes (e.g. `#282C34`, Tokyo Night, Solarized, Catppuccin Latte).
   - When a floating right-side drawer (`AgentSessionDetailDrawerPanel`) overlays
     a same-theme terminal canvas, preserve clear visual separation with a crisp
     leading seam (outer dark boundary + inner specular rim) and multi-stop drop
     shadow with unclipped host layers.
   - For all UI highlights, active selections, focus borders, and brand tints,
     ALWAYS use `AdeckHighlight` (crisp right-sidebar sky-cyan) rather than dark
     system blue (`Color.blue` / `#007AFF`) or bare `Color.accentColor`; see
     `.agents/rules/brand-highlight-color.md`.
   - For Left Sidebar categorical project group colors (`VerticalTabRail`,
     `VerticalTabRailAppKitView`), user-picked `TerminalTabColor` labels/dots,
     status indicators, and Bot rail accents (`AdeckDaemonRailSectionView`,
     `AdeckDaemonBotVisualStyle`), ALWAYS use appearance-aware dynamic colors
     via `TabRailAdaptiveColor` (`TabRailAdaptiveColor.swift`) so Light Mode
     achieves WCAG-legible contrast across all hues (especially yellow, green,
     cyan, and orange) and live theme switches repaint immediately without
     stale cached `CGColor`s.
   - If a window uses a custom `NSWindow.backgroundColor`, use
     `AdeckTerminalTheme.nsBackgroundColor` / `nsFrameBackgroundColor` (or
     `IsolatedPreviewHost.applyChrome(to:)` / `.windowBackgroundColor`) and
     observe `AdeckTerminalTheme.didChangeNotification` so the backing color
     updates live when the user switches themes.

2. **Panels / Popovers Attached to a Terminal Window** (e.g., Global Status
   Panel, Branch Picker, Command Palette):
   - Mirror the host window's `effectiveAppearance` and observe live
     `effectiveAppearance` changes so switching themes updates open panels
     immediately.

3. **Isolated Preview Processes** (e.g., File Preview, Diff Review, Agent
   Session Preview):
   - Apply `IsolatedPreviewHost.applyTerminalAppearance(...)` /
     `IsolatedPreviewHost.applyChrome(to: window, ...)` backed by
     `NSAppearance.matchingTerminal(config:preferredDark:)` so isolated child
     processes match the active theme instead of falling back to macOS default
     light mode.

4. **Embedded Winc Editors and Markdown Views**:
   - Pass the active `colorScheme` / `isDark` state into Winc theme/palette
     configuration and refresh on appearance changes so editor chrome, code
     syntax, diff highlights, and Markdown styling switch seamlessly between
     light and dark themes.

5. **Search Inputs in Windows, Bars, and Popovers**:
   - Every search bar, find overlay, or searchable popover/panel MUST reliably
     acquire keyboard focus when presented (and on `⌘F` re-focus) using
     `.autoFocusOnAppear(...)` (or `.adeckHUDAutoFocusOnAppear(...)` in
     `AdeckKit`) rather than bare synchronous `.onAppear { isFocused = true }`.
   - For search bars hosted inside shared tab-group chrome that
     `TabGroupChromeCoordinator` reparents across tab windows (Right Sidebar,
     Left Rail, warm AdeckDaemon host), suppress focus re-assertion on
     reparented `.onAppear` via `.environment(\.adeckAutoFocusReassertsOnReappear, false)`
     and `reassertOnReappear: false` (plus `enabled: searchFocusTrigger > 0`
     when a persisted query keeps the bar mounted across module switches) so
     switching tabs never steals keyboard focus away from the terminal.

## Verification Checklist for New Windows

Before shipping any new window, panel, drawer, or popover:
- Switch to a **dark theme** (e.g., Default Colors / TokyoNight) and a **light
  theme** (e.g., Catppuccin Latte / GitHub Light Default), as well as a
  **conditional theme** (`light:…,dark:…`), and confirm the window updates live
  with legible contrast across titlebar, headers, borders, text, icons, and
  controls.
- Verify no stale `window-theme` override is written by Settings UI; window
  appearance must remain driven by the active `theme`.
