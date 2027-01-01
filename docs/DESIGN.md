<p align="left">
  <a href="../README.md">← Adeck README</a> · <a href="../README.zh-CN.md">简体中文</a> · <a href="../Rules/README.md">Rules Index</a>
</p>

# Adeck Design System (`DESIGN.md`)

> Single design-language reference for macOS (`Desktop/Mac/`), iOS (`Mobile/iOS/`),
> and companion web surfaces. Pairs with hard interaction invariants in
> `.agents/rules/desktop-interaction-paradigm.md`,
> `.agents/rules/brand-highlight-color.md`, and
> `.agents/rules/window-theme-support.md`.

---

## 1. Design Philosophy: Native Restraint, High Signal

Adeck is a **native pro-tool cockpit** for engineers supervising parallel AI Coding
Agents alongside GPU terminals, diffs, and remote hosts. Our visual north star is
**macOS native craft (Apple HIG / Tahoe Liquid Glass) + Linear / Raycast / Ghostty
restraint**:

- **Content first, chrome quiet**: Terminal text, code diffs, and Agent responses
  own visual dominance. Chrome, toolbars, borders, and badges recede until needed.
- **Less, but better (Dieter Rams)**: Every border, pill, icon, and divider must
  earn its pixels. Prefer spacing and typographic contrast over nested boxes.
- **Single-place state**: Never show two spinners, two status badges, or two
  counters for the same state inside one visual scope.
- **Zero "AI slop"**: No decorative purple-blue gradients, no glass-on-glass mud,
  no triple-nested card wrappers, no generic floating `×` buttons replacing native
  macOS traffic lights, and no rainbow badge spam.

---

## 2. Color System & Brand Highlight (`AdeckHighlight`)

All interactive highlights, active selections, focus rings, and brand tints MUST
come from `AdeckHighlight` (macOS / `AdeckHUD`) or `Theme.accent*` (iOS) — never
bare `Color.blue`, `#007AFF`, `NSColor.systemBlue`, or ad-hoc `.indigo`/`.teal`.

| Role | Dark Mode | Light Mode | Restraint Rule |
| --- | --- | --- | --- |
| **Brand Accent** (`accent`) | `#47B8DB` | `#2485A8` | Translucent selection fills (`10–18%`), focus rings, active indicators, `.tint(...)` |
| **Active Ink** (`foreground`) | `#7AE0F5` | `#1B7B9E` | Active tab labels, SF Symbols, branch badges, links (WCAG AA >= 4.5:1 in Light) |
| **Solid Primary** (`solidFill`) | `#298FB3` | `#1B7B9E` | At most **one** prominent solid CTA per dialog/footer carrying `.white` text |
| **Success** | System Green | System Green | Connected, passed, added lines (`+`), approved |
| **Attention / Approval** | System Amber/Orange | System Amber/Orange | Waiting for human approval, caution, dirty state |
| **Destructive / Error** | System Red | System Red | Failed, deleted lines (`-`), separated destructive actions |
| **Hibernated / Idle Sleep** | System Indigo | System Indigo | Sleeping / hibernated Agent tabs only (never general selection) |

**Highlight budget**: Accent color is scarce. If more than ~10% of a panel is
cyan, demote secondary elements back to neutral semantic hierarchy
(`.primary` / `.secondary` / `.tertiary`).

---

## 3. Typography & Information Hierarchy

- **UI Chrome**: System San Francisco (`SF Pro`), leaning on weight + opacity
  hierarchy before jumping font sizes:
  - Window / Section Title: `14–16pt` `.semibold` (macOS) / `.headline` (iOS)
  - Primary List Row / Control: `12.5–13pt` `.medium` / `.regular`
  - Secondary Metadata / Subtitle: `11–11.5pt` `.secondary`
  - Micro Badge / Shortcut Hint: `10–10.5pt` `.medium` `.monospaced`
- **Code, Paths, Diffs, IDs, Numbers**: Monospaced (`SF Mono` / user terminal font)
  with `.monospacedDigit()` on all live counters (CPU%, RAM, token counts, timers)
  so numbers never jitter horizontally on update.
- **Line limits & truncation**: Use `.lineLimit(1)` + `.truncationMode(.middle)`
  for file paths and `.tail` for session titles; pair truncated strings with
  explicit `.help(...)` tooltips.

---

## 4. Spatial Rhythm, Concentric Corners & Density

- **4pt base grid**: Standard steps `4`, `6`, `8`, `12`, `16`, `20`, `24`.
- **Concentric corner radius**: Nested containers MUST obey
  `innerRadius = max(4, outerRadius - padding)`. Never put a `12pt` pill inside
  a `10pt` card with `8pt` padding.
  - Window sheets / popovers: `12–14pt`
  - Cards / grouped containers: `8–10pt`
  - List row highlights / buttons / chips: `6–7pt`
  - Compact micro-badges: `Capsule()` or `4–5pt`
- **Borders vs. fills**: On Dark surfaces, use `0.5–1pt` hairline strokes
  (`Color.white.opacity(0.08–0.12)`) rather than heavy opaque borders. Avoid
  nesting bordered cards inside bordered cards; flatten with `Divider()` or
  whitespace instead.

---

## 5. Adaptive Surfaces & macOS 26 Liquid Glass

- **Follow active theme everywhere**: Every window, panel, drawer, popover, and
  preview must look intentional in **Dark**, **Light**, and `light:...,dark:...`
  system-adaptive modes.
- **Liquid Glass (`NSGlassEffectView` / `.glassEffect`) discipline**:
  - Reserve glass for **navigation/floating chrome** (floating capsules, HUD,
    toolbars, transient popovers) — never behind dense scrollable text, diffs, or
    terminal grids.
  - Keep glass container counts bounded (GPU compositing budget) and always test
    with **Reduce Transparency** / **Increase Contrast** enabled.
  - Fall back gracefully to native semantic materials (`.ultraThinMaterial` /
    `NSVisualEffectView`) on macOS 14–15.

---

## 6. Motion & Micro-Interaction Craft

Inspired by native Apple physics and Emil Kowalski's design-engineering bar:

- **Default to no animation for frequent pro-tool actions**: Switching tabs,
  opening pickers, typing, or filtering lists must feel **instant** (0ms delay).
- **Use motion only for spatial continuity**: Drawer slide-ins, AdeckHUD notch
  morphing, checklist expand/collapse, and iOS sheet gestures should use crisp,
  interruptible springs (e.g., `response: 0.22–0.28, dampingFraction: 0.86–0.92`)
  — never sluggish `0.4s+` eases or bouncy novelty springs.
- **Tactile feedback without layout shift**: Hover highlights, copy checkmarks,
  and pressed states must preserve fixed layout frames so neighboring controls
  never jump.
- **Respect `accessibilityReduceMotion`**: Replace spatial slides/morphs with
  subtle cross-fades or instant state swaps when Reduce Motion is enabled.

---

## 7. Native Platform Ergonomics

- **macOS**: Keep native top-left traffic lights on titled windows; never hide
  `.closeButton` to draw a custom `×`. Wire `⌘W`, `⌘C`, layered `Escape`, arrow
  navigation, right-click context menus, and `ShortcutTooltipFormatter` hints.
- **iOS**: Respect safe areas, thumb reach, native `NavigationStack` / sheet
  detents, subtle `MobileHaptics` on decisive confirmations, and dynamic keyboard
  avoidance without jumping scroll positions.
- **Code / Diff / Markdown on macOS**: Always render through Winc
  (`WincEditorView` / `WincEditorController`); never hand-roll `NSTextView`.
