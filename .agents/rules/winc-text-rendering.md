# All macOS Text, Code, Diff, and Merge Rendering Must Use Winc

All rich text, source code, diff, three-way merge, and Markdown document rendering
in the Adeck macOS app MUST use the embedded **Winc** engine (`Desktop/Vendor/winc-embed` +
`Desktop/Mac/Sources/Features/WincEditor/` — `WincEditorController`, `WincEditorView`,
`WincEditorNSView`, and `WincInlineMarkdownView`).

## Mandatory Requirements

- **Use Winc for every text/code/diff/merge surface**: Any feature that renders
  source code, editable files, side-by-side/inline diffs, three-way conflict merges,
  code previews, or multi-block Markdown documents MUST render through `winc-embed`
  (`winc_render::Frame`, `winc_syntax`, `winc_editor::Document`, `winc_editor::diff_view`).
- **Do not hand-roll replacement text editors**: Never introduce custom `NSTextView`,
  `NSScrollView` line-number rulers, custom Core Graphics code/diff drawing in Swift,
  or SwiftUI `Text`-based code viewers to replace or duplicate Winc rendering.
- **Extend `Desktop/Vendor/winc-embed` when a new text layout mode is needed**: If a new
  text/code presentation mode does not yet exist in `winc-embed` (for example,
  three-way merge), add it directly inside `Desktop/Vendor/winc-embed` reusing Winc's `Palette`,
  `LayoutMetrics`, `winc_syntax::highlight_line`, `winc_editor::Document`,
  `winc_render::Frame`, and `WincEditorView` host pipeline — checking upstream
  `Desktop/Vendor/winc/` first for existing primitives and visual conventions.
- **Acceptable non-Winc text controls**: Standard single-line or short UI chrome
  controls (buttons, labels, badges, search fields, commit message inputs, modal
  prompts, and compact status snippets) remain native SwiftUI/AppKit controls.
- **Strict-width Markdown layout invariant**: All Markdown preview and inline
  conversation rendering MUST route block layout through
  `Desktop/Vendor/winc-embed/src/markdown_layout.rs` (`layout_block_strict`) with
  `bleed: (0.0, 0.0)` and column-level clip bounds (`col_clip`) rather than
  calling raw `winc_typeset::Cx::block` directly. Tables (including those nested
  in quotes, lists, footnotes, and `<details>`) must strictly fit within the
  active column width via sqrt-weighted water-filling column sizing (falling
  back to a column-clamped horizontal scroller only for extreme column counts),
  and overflowing Mermaid diagrams, display math, and inline math must scale
  to stay within `[x, x + width]`. Keep `Desktop/Vendor/winc` unmodified.

## Why

- Guarantees consistent typography, tree-sitter/Winc syntax highlighting, `WINC_NIGHT`
  / `WINC_DAY` palette fidelity, IME & selection handling, and sub-millisecond
  viewport-virtualized rendering across every editor, diff, preview, and merge window.
- Prevents AppKit/SwiftUI hosting layout glitches and divergent custom text renderers.
