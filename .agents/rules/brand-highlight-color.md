# Canonical Brand Highlight Color (`AdeckHighlight`)

Every highlight, active selection, focus ring, interactive badge, selected
tab/chip/card, and brand tint across Adeck (macOS app, `AdeckHUD`, embedded
Winc chrome/palettes, iOS app, and Web/Cloud surfaces) MUST use the **crisp
sky-cyan highlight palette** anchored to the Right Sidebar — never dark or
heavily saturated system blue (`#007AFF`, `Color.blue`, `NSColor.systemBlue`,
`#225BE3`, `#3276F2`, `#2B66D2`, `#4388F7`), bare unconfigured
`Color.accentColor` / `NSColor.controlAccentColor`, or inconsistent `.indigo` /
`.teal` substitutes.

## 1. Canonical Palette Tokens (Single Source of Truth)

All macOS surfaces (`Desktop/Mac/Sources/` and `Desktop/Mac/AdeckKit/Sources/AdeckHUD/`)
MUST source highlight colors from `AdeckHighlight`
(`Desktop/Mac/AdeckKit/Sources/AdeckHUD/AdeckHighlight.swift`). Never duplicate
raw RGB/hex highlight literals in feature views.

| Semantic Token | Dark Mode | Light Mode | Use |
| --- | --- | --- | --- |
| `AdeckHighlight.accent` / `nsAccent` | `#47B8DB` (`sRGB 0.28, 0.72, 0.86`) | `#2485A8` (`sRGB 0.14, 0.52, 0.66`) | Tinted fills (`opacity(0.10–0.18)`), borders/strokes (`opacity(0.24–0.55)`), focus rings, active indicators/dots, dividers, insertion point, SwiftUI `.tint(...)`, and `AccentColor.colorset` |
| `AdeckHighlight.foreground` (`accentBright`) / `nsForeground` | `#7AE0F5` (`sRGB 0.48, 0.88, 0.96`) | `#1B7B9E` (`sRGB 0.106, 0.482, 0.620`) | Active/selected foreground text, SF Symbols, branch badges, checkmarks, links (matches the Right Sidebar active tab pill in Dark Mode and meets WCAG AA >= 4.5:1 on white in Light Mode) |
| `AdeckHighlight.solidFill` / `nsSolidFill` | `#298FB3` (`sRGB 0.16, 0.56, 0.70`) | `#1B7B9E` (`sRGB 0.106, 0.482, 0.620`) | Solid filled badges, count capsules, update pills, and prominent primary buttons carrying `.white` text/icons |
| `AdeckHighlight.softFill` / `softFill(for:prominent:)` | `accent @ 0.14–0.18` | `accent @ 0.10–0.14` | Selected chips, pills, cards, tabs, and highlighted list rows |
| `AdeckHighlight.softBorder` / `softBorder(for:prominent:)` | `accent @ 0.30–0.50` | `accent @ 0.30–0.48` | Borders around selected chips, cards, pills, and focused inputs |
| `AdeckHighlight.onBrightFill` | `#061820` | `#FFFFFF` | High-contrast ink rendered directly on top of a solid `accent` surface |

### Cross-Surface Mirrors

- **macOS & iOS Asset Catalogs**:
  - `Desktop/Mac/Assets.xcassets/AccentColor.colorset/Contents.json`
  - `Mobile/iOS/AdeckMobile/Resources/Assets.xcassets/AccentColor.colorset/Contents.json`
  Both define Light/Any (`#2485A8`) and Dark (`#47B8DB`) sRGB entries so native
  controls (`Toggle`, `Checkbox`, `Picker`, focus rings) match automatically.
- **Winc Embedded Engine & Chrome**:
  - `Desktop/Vendor/winc-embed/src/palette.rs` (`caret`, `accent`, `accent_fill`,
    `selection`, `preedit_*`, `diff_modified`)
  - `Desktop/Mac/Sources/Features/WincEditor/WincWorkspace.swift` (`WincChromePalette`)
  - `Desktop/Mac/Sources/Features/Terminal/WincGitChangesView.swift` (`WincGitPalette`)
- **iOS Theme & Orca Terminal**:
  - `Mobile/iOS/AdeckMobile/Theme/Theme.swift` (`Theme.accent`,
    `Theme.accentForeground`, `Theme.accentSolidFill`, `Theme.linkBlue`,
    `Theme.diffHunkBg`)
  - `Mobile/iOS/AdeckMobile/Features/Terminal/OrcaTerminalTypes.swift` and
    `Mobile/iOS/AdeckMobile/Resources/OrcaTerminal/index.html` (`#47B8DB`)
- **Web & Cloud Console (private `adeck-cloud` companion repo)**:
  - `Web/src/styles/tokens.css` and `Server/app/static/console/console.css`
    (`--accent` crisp sky-cyan in both dark and light themes)

## 2. Implementation Invariants

1. **Always prefer `AdeckHighlight` over bare `Color.accentColor` / `NSColor.controlAccentColor` in custom macOS UI**:
   - On macOS, a user who chooses a non-Multicolor System Accent overrides
     `Color.accentColor` and `NSColor.controlAccentColor` back to macOS dark
     royal blue (`#007AFF`). Using `AdeckHighlight` guarantees consistent crisp
     sky-cyan across all Adeck surfaces regardless of system accent settings,
     and cleanly separates luminous foreground (`#7AE0F5`) from translucent
     fills/borders (`#47B8DB`) and white-text solid fills (`#298FB3`).
2. **Use the right semantic role for contrast**:
   - Active icons, labels, branch pills, checkmarks, links -> `AdeckHighlight.foreground` (or `.foreground(for: colorScheme)`).
   - Translucent selection fills, borders, focus rings, dividers, indicators, `.tint(...)` -> `AdeckHighlight.accent` (or `softFill` / `softBorder`).
   - Filled pills, count badges, or `.borderedProminent` buttons with `.white` text -> `AdeckHighlight.solidFill`.
   - Dark-only HUD surfaces (e.g., `NotchPanelView`) -> `AdeckHighlight.darkForeground` / `darkAccent` / `darkSolidFill`.
3. **Never introduce hardcoded dark blues or `.indigo` / `.teal` UI highlights**:
   - Do not use `Color.blue`, `.blue`, `NSColor.systemBlue`, `.indigo`, or
     legacy royal-blue hexes (`#007AFF`, `#225BE3`, `#3276F2`, `#2B66D2`,
     `#4388F7`) for active states, selected tabs/chips/cards, primary action
     tints, or info highlight banners.

## 3. Allowed Carve-Outs (Do NOT Overwrite)

Keep intentional non-highlight colors where color carries domain meaning:

- **ANSI terminal palettes & theme previews** (`palette.blue`, SGR 34/94).
- **User-selectable rainbow tab color swatches** (`TerminalTabColor.blue`
  alongside purple, pink, red, orange, yellow, green, teal, graphite — though
  the swatch selection ring itself MUST use `AdeckHighlight.nsAccent`).
- **Syntax highlighting tokens** inside code editors (`winc-embed` `syntax_*`).
- **Third-party Agent brand icons** (`AgentBrandIcon`, `MascotView`).
- **Semantic status colors**: green = success/added/connected, amber/orange =
  warning/approval/pending, red = error/deleted/destructive, indigo
  (`.indigo` / `.systemIndigo`) = hibernated / sleeping Agent state in tab
  rails and hover cards.
- **Multi-category icon badges (non-selected state)**: distinct categorical
  icon colors in Settings sidebar categories, Adeck Cloud asset categories, and
  messaging channel badges (for example Feishu `.teal`) — active selection,
  focus rings, and interactive highlights MUST still use `AdeckHighlight`.

## 4. Verification Gate

- Run `swift test` in `Desktop/Mac/AdeckKit/` (`AdeckHighlightTests` verifies exact
  sRGB values in `.darkAqua` and `.aqua` plus WCAG contrast invariants).
- Verify new/modified UI surfaces in both **Dark** and **Light** themes to
  confirm crisp sky-cyan highlight consistency with the Right Sidebar and full
  text/icon legibility.
