---
name: macos-ui-craft
description: Design, build, critique, and polish native macOS (SwiftUI/AppKit, macOS 14–26 Liquid Glass) and iOS 18 UI surfaces for Adeck. Combines Apple HIG, Emil Kowalski's micro-interaction craft, and Dieter Rams' subtraction critique with Adeck's DESIGN.md and macos-verifier screenshot review. Trigger whenever designing a new UI surface, refactoring a complex panel/window/drawer/sheet, or auditing UI quality and polish.
---

# macOS & iOS UI Craft (`macos-ui-craft`)

Use this skill to elevate Adeck UI work from "it compiles" to **native, restrained,
pro-tool craft** aligned with `docs/DESIGN.md` and Apple HIG.

## Phase 1: Design Before Code (30-Second Checklist)

Before writing SwiftUI/AppKit code for any new or reworked UI surface, settle
these 5 decisions explicitly:

1. **Window & Scope Archetype**: Which native archetype is this? (App-wide
   independent `NSWindow`, secondary workspace window, titlebar transient
   popover, single-tab overlay, or iOS sheet/push view.) Never attach app-wide
   dialogs to a single `TerminalWindow` via `addChildWindow`.
2. **Primary Signal vs. Supporting Metadata**: Name the **one** primary thing
   the user scans first (e.g., active prompt/diff, approval command, target
   session). Demote everything else to secondary weight/opacity or progressive
   disclosure (hover/expand/inspector).
3. **Native Primitives First**: Prefer native macOS/iOS controls, standard
   traffic lights, `NavigationSplitView`/inspectors, native context menus, and
   `WincEditorView` (for all code/diff/Markdown on macOS) over custom web-like
   widgets.
4. **Color & Surface Plan**:
   - Use `AdeckHighlight` (macOS) / `Theme.accent*` (iOS) strictly for active
     focus/selection — never `Color.blue` / `#007AFF`.
   - Plan both **Dark** and **Light** modes (and macOS 26 Liquid Glass vs.
     macOS 14–15 fallback) up front.
5. **Interaction & State Matrix**: Account for all 5 states before coding:
   `empty`, `loading` (zero-flicker / stale-while-revalidate), `populated`,
   `error` (actionable retry), and `busy/optimistic` (frame-0 feedback, single
   spinner/badge only).

## Phase 2: Implementation Craft Rules

- **Concentric Geometry**: Enforce `innerRadius = max(4, outerRadius - padding)`
  on every nested card, chip, input, or button.
- **Zero Layout Jitter**: Apply `.monospacedDigit()` to live numbers (CPU, RAM,
  token counts, durations) and keep fixed icon/badge widths so toggling states
  (e.g., `Copy` -> `Copied`) never shifts sibling controls.
- **Restrained Motion**:
  - Frequent actions (tab switch, picker open, list filter, typing) -> **0ms
    instant**, no animation.
  - Spatial transitions (drawer, HUD morph, collapsible checklist, sheet) ->
    crisp interruptible spring (`response: 0.22–0.28, dampingFraction: 0.86–0.92`),
    honoring `accessibilityReduceMotion`.
- **Keyboard & Context Essentials**: Wire `ShortcutTooltipFormatter` on every
  shortcut-backed control, right-click context menu on every list/item row,
  auto-focus on search/input appear, and layered `Escape` dismissal.
- **Bounded Resources**: Release offscreen editors/surfaces on close/hide; avoid
  per-row timers, excessive glass layers, or $O(n^2)$ layout passes.

## Phase 3: Visual Critique & Polish Pass (Subtraction Audit)

After implementing a substantial UI change (or when asked to polish/review UI),
run a ruthless **Dieter Rams / Squint Test critique** — ideally on real
screenshots captured via `macos-verifier` (or Xcode preview / isolated Debug
run) in both **Dark** and **Light** modes:

1. **Squint Test (Hierarchy)**: Blur your eyes at the screen — does the primary
   content/action pop immediately, or do 5 competing pills/borders shout equally?
2. **Subtraction Pass**: Remove any border, divider, background box, or status
   badge whose removal makes the layout calmer without losing clarity. Never
   stack a bordered card inside another bordered card.
3. **Single-Place State Check**: Confirm there are zero duplicate spinners,
   redundant "Running" pills, or repeated titles in the same visual scope.
4. **Alignment & Optical Balance**: Check baseline alignment between SF Symbols
   and text, consistent 4pt-grid padding, symmetric margins around titlebar
   controls, and clean truncation with `.help(...)` tooltips.
5. **Theme & Contrast Audit**: Confirm legible contrast in both Light and Dark
   modes (especially `AdeckHighlight.foreground` in Light Mode) and zero blank
   surfaces or clipped overlays on smaller window widths.

## Output Format for Critique Mode

When asked to critique an existing screen or PR, report findings as terse,
actionable items ordered by visual/ergonomic impact:

- `[High|Medium|Low] <file:line> — <concrete flaw> -> <exact subtraction or polish fix>`
