//! Viewport-virtualized CPU rendering using upstream `winc-render` offscreen frames.
//!
//! Only the lines currently visible in the viewport are read, syntax-highlighted, and
//! rasterized into the offscreen BGRA pixel buffer, keeping frame times under ~1 ms
//! even for multi-gigabyte `LargeText` documents.

use std::ops::Range;
use std::time::{SystemTime, UNIX_EPOCH};

use unicode_width::UnicodeWidthChar;
use winc_core::movement::matching_bracket;
use winc_core::text::{MAX_LINE_CHARS, char_cells};
use winc_core::wrap::breaks as compute_wrap_breaks;
use winc_core::{Lines, Selection};
use winc_editor::Document;
use winc_editor::diff_view::{DiffSide, DiffView, LEFT, RIGHT, SideRow, marks_cover_line};
use winc_editor::git::Blame;
use winc_render::{FontKind, Frame, Metrics, Rect, Stroke};
use winc_syntax::{Token, highlight_line};

use crate::palette::{DiffShade, Palette};
use crate::preview::{MarkdownSearchSpec, PreviewState, WincPreviewMode};
use crate::{ContentMode, DiffLayout, DragState, WincEmbed};

/// Horizontal padding between the gutter separator and the first text column.
pub const TEXT_PAD: f32 = 10.0;
/// Right margin inside the gutter before the divider line (leaves room for fold chevrons).
pub const GUTTER_PAD_RIGHT: f32 = 16.0;
/// Width of the fold-chevron strip along the right edge of the gutter.
pub const FOLD_GUTTER_W: f32 = 14.0;
/// Left margin inside the gutter.
pub const GUTTER_PAD_LEFT: f32 = 10.0;
/// Width of the connecting ribbon between left and right diff panes.
pub const DIFF_RIBBON_W: f32 = 22.0;
/// Width of the change accent strip on the left edge of diff code panes.
pub const DIFF_EDGE_W: f32 = 3.0;
/// Width of the vertical overlay scrollbar track hit area.
pub const SCROLLBAR_HIT_W: f32 = 12.0;
/// Alias for vertical scrollbar width used in wrap column calculations.
pub const SCROLLBAR_W: f32 = SCROLLBAR_HIT_W;
/// Visual width of the overlay scrollbar thumb.
pub const SCROLLBAR_THUMB_W: f32 = 6.0;
/// Width of the optional right-side code minimap in file mode.
pub const MINIMAP_W: f32 = 72.0;
/// Width of the optional left-hand Git Blame gutter (matches upstream Winc `BLAME_W`).
pub const BLAME_GUTTER_W: f32 = 176.0;
/// Maximum number of lines to advance exact syntax state per frame before falling back
/// to local lookback approximation (`approx_highlight_state`).
const HIGHLIGHT_BUDGET: usize = 2_000;
/// Maximum characters rendered on one visible line (prevents pathological single-line stall).
const MAX_RENDER_BYTES: usize = 64 * 1024;

/// Computed metrics for the current viewport frame.
#[derive(Debug, Clone, Copy)]
pub struct LayoutMetrics {
    pub width: f32,
    pub height: f32,
    pub font_size: f32,
    pub line_height: f32,
    pub baseline_offset: f32,
    pub cell: f32,
    pub ui_font_size: f32,
}

impl LayoutMetrics {
    pub fn compute(width: f32, height: f32, font_size: f32, m: Metrics) -> Self {
        let line_height = (font_size * (20.0 / 13.0)).round().max(14.0);
        let text_h = m.ascent + m.descent;
        let baseline_offset = ((line_height - text_h) * 0.5 + m.ascent).round();
        Self {
            width,
            height,
            font_size,
            line_height,
            baseline_offset,
            cell: m.cell.max(4.0),
            ui_font_size: (font_size - 0.5).max(10.0),
        }
    }

    pub fn visible_rows(&self) -> f64 {
        (self.height / self.line_height).max(1.0) as f64
    }
}

/// Geometry of a single-file editor viewport.
#[derive(Debug, Clone, Copy)]
pub struct FileLayout {
    pub blame_gutter: Option<Rect>,
    pub gutter: Rect,
    pub fold_gutter: Rect,
    pub text: Rect,
    pub minimap: Option<Rect>,
}

/// Geometry of a side-by-side diff viewport.
#[derive(Debug, Clone, Copy)]
pub struct SideBySideLayout {
    pub left_gutter: Rect,
    pub left_text: Rect,
    pub ribbon: Rect,
    pub right_gutter: Rect,
    pub right_text: Rect,
}

/// Geometry of an inline (unified) diff viewport.
#[derive(Debug, Clone, Copy)]
pub struct InlineDiffLayout {
    pub old_gutter: Rect,
    pub new_gutter: Rect,
    pub sign_col: Rect,
    pub text: Rect,
}

pub fn digit_count(n: usize) -> usize {
    let mut v = n.max(1);
    let mut digits = 0;
    while v > 0 {
        digits += 1;
        v /= 10;
    }
    digits.max(3)
}

pub fn file_layout(lm: LayoutMetrics, line_count: usize) -> FileLayout {
    file_layout_with_options(lm, line_count, false, false)
}

pub fn file_layout_with_options(
    lm: LayoutMetrics,
    line_count: usize,
    show_minimap: bool,
    show_blame: bool,
) -> FileLayout {
    let digits = digit_count(line_count);
    let num_gutter_w = (GUTTER_PAD_LEFT + digits as f32 * lm.cell + GUTTER_PAD_RIGHT).ceil();
    let blame_gutter = if show_blame && lm.width >= BLAME_GUTTER_W + num_gutter_w + 180.0 {
        Some(Rect::new(0.0, 0.0, BLAME_GUTTER_W, lm.height))
    } else {
        None
    };
    let blame_w = blame_gutter.map_or(0.0, |b| b.w + 1.0);
    let gutter = Rect::new(blame_w, 0.0, num_gutter_w, lm.height);
    let fold_gutter = Rect::new(
        (gutter.right() - FOLD_GUTTER_W).max(gutter.x),
        0.0,
        FOLD_GUTTER_W.min(gutter.w),
        lm.height,
    );
    let minimap = if show_minimap && lm.width >= gutter.right() + MINIMAP_W + 180.0 {
        Some(Rect::new(lm.width - MINIMAP_W, 0.0, MINIMAP_W, lm.height))
    } else {
        None
    };
    let text_right = minimap.map_or(lm.width, |m| m.x);
    let text = Rect::new(
        gutter.right() + 1.0,
        0.0,
        (text_right - gutter.right() - 1.0).max(0.0),
        lm.height,
    );
    FileLayout {
        blame_gutter,
        gutter,
        fold_gutter,
        text,
        minimap,
    }
}

pub fn side_by_side_layout(lm: LayoutMetrics, left_lines: usize, right_lines: usize) -> SideBySideLayout {
    let half = ((lm.width - DIFF_RIBBON_W) * 0.5).floor().max(1.0);
    let left_digits = digit_count(left_lines);
    let right_digits = digit_count(right_lines);
    let left_gutter_w = (GUTTER_PAD_LEFT + left_digits as f32 * lm.cell + GUTTER_PAD_RIGHT).ceil();
    let right_gutter_w = (GUTTER_PAD_LEFT + right_digits as f32 * lm.cell + GUTTER_PAD_RIGHT).ceil();

    let left_gutter = Rect::new(0.0, 0.0, left_gutter_w.min(half * 0.4), lm.height);
    let left_text = Rect::new(
        left_gutter.right() + 1.0,
        0.0,
        (half - left_gutter.w - 1.0).max(0.0),
        lm.height,
    );
    let ribbon = Rect::new(half, 0.0, DIFF_RIBBON_W, lm.height);
    let right_x = ribbon.right();
    let right_w = (lm.width - right_x).max(0.0);
    let right_gutter = Rect::new(right_x, 0.0, right_gutter_w.min(right_w * 0.4), lm.height);
    let right_text = Rect::new(
        right_gutter.right() + 1.0,
        0.0,
        (right_w - right_gutter.w - 1.0).max(0.0),
        lm.height,
    );
    SideBySideLayout {
        left_gutter,
        left_text,
        ribbon,
        right_gutter,
        right_text,
    }
}

pub fn inline_diff_layout(lm: LayoutMetrics, left_lines: usize, right_lines: usize) -> InlineDiffLayout {
    let digits = digit_count(left_lines.max(right_lines));
    let col_w = (8.0 + digits as f32 * lm.cell + 8.0).ceil();
    let sign_w = (lm.cell + 10.0).ceil();
    let old_gutter = Rect::new(0.0, 0.0, col_w, lm.height);
    let new_gutter = Rect::new(old_gutter.right(), 0.0, col_w, lm.height);
    let sign_col = Rect::new(new_gutter.right() + 1.0, 0.0, sign_w, lm.height);
    let text = Rect::new(
        sign_col.right(),
        0.0,
        (lm.width - sign_col.right()).max(0.0),
        lm.height,
    );
    InlineDiffLayout {
        old_gutter,
        new_gutter,
        sign_col,
        text,
    }
}

/// Returns the X coordinate of the split divider in logical pixels.
pub fn split_divider_x(width: f32, ratio: f32) -> f32 {
    let min_pane = 180.0f32.min(width * 0.35);
    let clamped = ratio.clamp(0.2, 0.8);
    (width * clamped)
        .clamp(min_pane, (width - min_pane).max(min_pane))
        .round()
}

/// Renders the entire viewport into `embed.renderer`'s offscreen pixel buffer.
pub fn render_embed(embed: &mut WincEmbed) -> bool {
    let palette = embed.palette;
    let metrics = embed.renderer.metrics(FontKind::Mono, embed.font_size);
    let lm = LayoutMetrics::compute(embed.width, embed.height, embed.font_size, metrics);
    embed.last_metrics = lm;
    embed.caret_rect = None;

    let focused = embed.focused;
    let caret_visible = embed.caret_visible;
    let preedit = embed.preedit.clone();
    let tab_width = embed.tab_width;
    let mouse = embed.mouse_pos;
    let dragging_divider = matches!(embed.drag, DragState::SplitDivider);
    let font_size = embed.font_size;
    let sticky_scroll = embed.sticky_scroll;
    let minimap_enabled = embed.minimap;
    let blame_gutter_visible = embed.blame_gutter_visible;
    let inline_blame_visible = embed.inline_blame_visible;
    let hovered_blame_commit = embed.hovered_blame_commit;
    let hovered_link = embed.hovered_link.clone();
    let wrap_cols = embed.file_wrap_cols();
    // Ensure soft-wrap breaks stay in sync with current layout before drawing.
    embed.sync_word_wrap();
    let blame_snapshot = embed.blame.clone();

    // Extract search highlights for rendering without borrowing conflict.
    let search_matches: Vec<(usize, usize)> = embed.search.matches().to_vec();
    let search_current: Option<(usize, usize)> = embed.search.current_match();
    let markdown_search = embed.markdown_search_spec();
    let active_highlight_lines = match &embed.content {
        ContentMode::File { doc, .. } if doc.revision == embed.highlighted_revision => {
            embed.highlighted_lines
        }
        _ => None,
    };

    let mut new_caret_rect: Option<Rect> = None;

    // Clamp horizontal scroll to current visible content before rendering.
    let content = &mut embed.content;
    let drawn = embed.renderer.draw(|frame| {
        match content {
            ContentMode::Empty => {
                frame.rect(frame.bounds(), palette.background);
            }
            ContentMode::PreviewOnly { preview, .. } => {
                let area = frame.bounds();
                draw_preview(frame, preview, area, font_size, &palette, mouse, &markdown_search);
            }
            ContentMode::File {
                doc,
                preview,
                preview_mode,
                split_ratio,
                ..
            } => {
                // Keep live preview in sync with document edits whenever visible.
                if *preview_mode != WincPreviewMode::Source
                    && let Some(prev) = preview.as_mut()
                {
                    sync_preview_with_doc(prev, doc);
                }

                match (*preview_mode, preview.as_mut()) {
                    (WincPreviewMode::Preview, Some(prev)) => {
                        let area = frame.bounds();
                        draw_preview(frame, prev, area, font_size, &palette, mouse, &markdown_search);
                    }
                    (WincPreviewMode::Split, Some(prev)) if lm.width >= 360.0 => {
                        let div_x = split_divider_x(lm.width, *split_ratio);
                        let left_rect = Rect::new(0.0, 0.0, div_x, lm.height);
                        let left_lm = LayoutMetrics {
                            width: div_x,
                            ..lm
                        };
                        let max_x = if wrap_cols.is_some() {
                            0.0
                        } else {
                            file_max_scroll_x(doc, left_lm, tab_width)
                        };
                        doc.scroll_x = doc.scroll_x.clamp(0.0, max_x);
                        frame.within(left_rect, |frame| {
                            new_caret_rect = draw_file_mode(
                                frame,
                                doc,
                                left_lm,
                                &palette,
                                tab_width,
                                max_x,
                                focused,
                                caret_visible,
                                &preedit,
                                &search_matches,
                                search_current,
                                active_highlight_lines,
                                mouse,
                                wrap_cols,
                                sticky_scroll,
                                minimap_enabled,
                                hovered_link.as_ref().map(|(l, r, _)| (*l, r.clone())),
                                blame_snapshot.as_ref(),
                                blame_gutter_visible,
                                inline_blame_visible,
                                hovered_blame_commit,
                            );
                        });

                        let right_rect = Rect::new(
                            div_x + 1.0,
                            0.0,
                            (lm.width - div_x - 1.0).max(0.0),
                            lm.height,
                        );
                        draw_preview(
                            frame,
                            prev,
                            right_rect,
                            font_size,
                            &palette,
                            mouse,
                            &markdown_search,
                        );

                        // Crisp 1px vertical split divider (accented on hover/drag).
                        let hovering_div = dragging_divider
                            || mouse.is_some_and(|(mx, _)| (mx - div_x).abs() <= 4.0);
                        let div_color = if hovering_div {
                            palette.accent
                        } else {
                            palette.divider
                        };
                        let div_w = if hovering_div { 2.0 } else { 1.0 };
                        frame.rect(Rect::new(div_x, 0.0, div_w, lm.height), div_color);
                    }
                    _ => {
                        let max_x = if wrap_cols.is_some() {
                            0.0
                        } else {
                            file_max_scroll_x(doc, lm, tab_width)
                        };
                        doc.scroll_x = doc.scroll_x.clamp(0.0, max_x);
                        new_caret_rect = draw_file_mode(
                            frame,
                            doc,
                            lm,
                            &palette,
                            tab_width,
                            max_x,
                            focused,
                            caret_visible,
                            &preedit,
                            &search_matches,
                            search_current,
                            active_highlight_lines,
                            mouse,
                            wrap_cols,
                            sticky_scroll,
                            minimap_enabled,
                            hovered_link.as_ref().map(|(l, r, _)| (*l, r.clone())),
                            blame_snapshot.as_ref(),
                            blame_gutter_visible,
                            inline_blame_visible,
                            hovered_blame_commit,
                        );
                    }
                }
            }
            ContentMode::Diff {
                view,
                right_doc,
                layout,
                active_side,
                read_selection,
                scroll_line,
                scroll_x,
            } => {
                let max_x = diff_max_scroll_x(view, *layout, *scroll_line, lm, tab_width);
                *scroll_x = scroll_x.clamp(0.0, max_x);
                match *layout {
                    DiffLayout::SideBySide => {
                        new_caret_rect = draw_diff_side_by_side(
                            frame,
                            view,
                            right_doc.as_mut(),
                            lm,
                            &palette,
                            tab_width,
                            focused,
                            caret_visible,
                            *active_side,
                            *read_selection,
                            *scroll_line,
                            *scroll_x,
                            max_x,
                            &preedit,
                            &search_matches,
                            search_current,
                        );
                    }
                    DiffLayout::Inline => {
                        new_caret_rect = draw_diff_inline(
                            frame,
                            view,
                            right_doc.as_mut(),
                            lm,
                            &palette,
                            tab_width,
                            focused,
                            caret_visible,
                            *active_side,
                            *read_selection,
                            *scroll_line,
                            *scroll_x,
                            max_x,
                            &preedit,
                            &search_matches,
                            search_current,
                        );
                    }
                }
            }
            ContentMode::Merge(merge) => {
                new_caret_rect = crate::merge::draw_merge_three_way(
                    frame,
                    merge,
                    lm,
                    &palette,
                    tab_width,
                    focused,
                    caret_visible,
                    &preedit,
                    mouse,
                );
            }
            ContentMode::Conversation(conv) => {
                let area = frame.bounds();
                conv.render(frame, area, font_size, &palette, mouse, &markdown_search);
            }
        }
    });

    embed.caret_rect = new_caret_rect;
    drawn
}

#[allow(clippy::too_many_arguments)]
fn draw_file_mode(
    frame: &mut Frame<'_>,
    doc: &mut Document,
    lm: LayoutMetrics,
    palette: &Palette,
    tab_width: usize,
    max_scroll_x: f32,
    focused: bool,
    caret_visible: bool,
    preedit: &str,
    search_matches: &[(usize, usize)],
    search_current: Option<(usize, usize)>,
    highlighted_lines: Option<(usize, usize)>,
    mouse: Option<(f32, f32)>,
    wrap_cols: Option<usize>,
    sticky_scroll: bool,
    minimap_enabled: bool,
    hovered_link: Option<(usize, Range<usize>)>,
    blame: Option<&Blame>,
    blame_gutter_visible: bool,
    inline_blame_visible: bool,
    hovered_blame_commit: Option<u32>,
) -> Option<Rect> {
    let line_count = doc.text().line_count().max(1);
    let show_blame = blame_gutter_visible && blame.is_some();
    let layout = file_layout_with_options(lm, line_count, minimap_enabled, show_blame);
    let blame_age_range = blame.map(blame_ages).unwrap_or((0, 0));
    let now_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs() as i64);

    // Optional left-hand Git Blame gutter + separator
    if let Some(bg) = layout.blame_gutter {
        frame.rect(bg, palette.gutter_bg);
        frame.rect(
            Rect::new(bg.right(), 0.0, 1.0, lm.height),
            palette.divider,
        );
    }

    // Gutter background and separator
    frame.rect(layout.gutter, palette.gutter_bg);
    frame.rect(
        Rect::new(layout.gutter.right(), 0.0, 1.0, lm.height),
        palette.divider,
    );

    let total_rows = doc.folds().row_count(line_count).max(1);
    let scroll_line = doc.scroll_line.clamp(0.0, (total_rows as f64 - 1.0).max(0.0));
    let scroll_x = if wrap_cols.is_some() { 0.0 } else { doc.scroll_x.max(0.0) };
    let first_row = scroll_line.floor() as usize;
    let frac_y = (scroll_line - scroll_line.floor()) as f32 * lm.line_height;
    let visible_count = (lm.height / lm.line_height).ceil() as usize + 2;
    let segments = doc.folds().segments(first_row, visible_count, line_count);

    // Compute foldable block starts only while pointer is over the gutter.
    let hover_in_gutter = mouse.is_some_and(|(mx, my)| layout.gutter.contains(mx, my));
    let foldable_lines: Vec<usize> = if hover_in_gutter && doc.can_fold() {
        doc.block_starts(segments.iter().flat_map(|r| r.clone()), tab_width)
    } else {
        Vec::new()
    };

    let lang = doc.highlighter.language();

    // Primary + extra cursors / selections
    let sel = doc.selection;
    let mut all_selections: Vec<Selection> = Vec::with_capacity(1 + doc.extra_selections().len());
    all_selections.push(sel);
    all_selections.extend_from_slice(doc.extra_selections());
    let (caret_line, caret_col) = doc.text().pos_to_line_col(sel.head);

    // Matching bracket pair around the primary caret (bounded scan).
    let bracket_pair = matching_bracket(doc.text(), sel.head, 100_000);
    let bracket_positions: [Option<(usize, usize)>; 2] = match bracket_pair {
        Some((open, close)) => [
            Some(doc.text().pos_to_line_col(open)),
            Some(doc.text().pos_to_line_col(close)),
        ],
        None => [None, None],
    };

    let mut caret_rect = None;
    let mut num_buf = String::with_capacity(16);
    let mut tokens = Vec::with_capacity(64);
    let mut chars_buf = Vec::with_capacity(256);

    for seg in &segments {
        let mut state = doc
            .highlight_state(seg.start, HIGHLIGHT_BUDGET)
            .unwrap_or_else(|| doc.approx_highlight_state(seg.start));

        for line_idx in seg.clone() {
            let line_first_row = doc.folds().row_of(line_idx);
            let line_start_pos = doc.text().line_start(line_idx);
            let line_obj = doc.text().line_prefix(line_idx, MAX_RENDER_BYTES);
            let slice = line_obj.slice();
            let line_str: std::borrow::Cow<'_, str> = match slice.as_str() {
                Some(s) => std::borrow::Cow::Borrowed(s),
                None => std::borrow::Cow::Owned(slice.to_string()),
            };

            chars_buf.clear();
            chars_buf.extend(line_str.chars());
            let line_char_len = chars_buf.len();
            let line_end_pos = line_start_pos + line_char_len;

            tokens.clear();
            if chars_buf.len() <= MAX_LINE_CHARS {
                state = highlight_line(lang, &chars_buf, state, &mut tokens);
            }

            let is_collapsed = doc.folds().is_collapsed(line_idx);
            let is_foldable = is_collapsed || foldable_lines.binary_search(&line_idx).is_ok();
            let is_caret_line = line_idx == caret_line;
            let is_highlighted = highlighted_lines
                .is_some_and(|(start, end)| line_idx >= start && line_idx <= end);

            let breaks = if let Some(wcols) = wrap_cols
                && doc.folds().rows_of(line_idx) > 1
            {
                Some(compute_wrap_breaks(&chars_buf, wcols, tab_width))
            } else {
                None
            };
            let part_count = breaks.as_ref().map_or(1, |b| b.rows());

            for part in 0..part_count {
                let visual_row = line_first_row + part;
                if visual_row < first_row {
                    continue;
                }
                let y = (visual_row - first_row) as f32 * lm.line_height - frac_y;
                if y >= lm.height {
                    break;
                }

                let part_range = match &breaks {
                    Some(b) => b.range(part, line_char_len),
                    None => 0..line_char_len,
                };
                let indent_cells = match &breaks {
                    Some(b) => b.indent_of(part),
                    None => 0,
                };
                let part_origin_x = layout.text.x + TEXT_PAD - scroll_x + indent_cells as f32 * lm.cell;
                let row_rect = Rect::new(layout.text.x, y, layout.text.w, lm.line_height);
                let gutter_row_rect = Rect::new(layout.gutter.x, y, layout.gutter.w, lm.line_height);

                if is_highlighted {
                    frame.rect_clipped(
                        gutter_row_rect,
                        palette.line_highlight_gutter,
                        0.0,
                        layout.gutter,
                    );
                    frame.rect_clipped(
                        Rect::new(layout.gutter.x, y, DIFF_EDGE_W, lm.line_height),
                        palette.line_highlight_edge,
                        0.0,
                        layout.gutter,
                    );
                    frame.rect_clipped(row_rect, palette.line_highlight_bg, 0.0, layout.text);
                    if let Some((hl_start, hl_end)) = highlighted_lines {
                        if line_idx == hl_start && part == 0 {
                            frame.rect_clipped(
                                Rect::new(layout.gutter.x, y, layout.gutter.w, 1.0),
                                palette.line_highlight_border,
                                0.0,
                                layout.gutter,
                            );
                            frame.rect_clipped(
                                Rect::new(layout.text.x, y, layout.text.w, 1.0),
                                palette.line_highlight_border,
                                0.0,
                                layout.text,
                            );
                        }
                        if line_idx == hl_end && part + 1 == part_count {
                            let bottom_y = (y + lm.line_height - 1.0).max(y);
                            frame.rect_clipped(
                                Rect::new(layout.gutter.x, bottom_y, layout.gutter.w, 1.0),
                                palette.line_highlight_border,
                                0.0,
                                layout.gutter,
                            );
                            frame.rect_clipped(
                                Rect::new(layout.text.x, bottom_y, layout.text.w, 1.0),
                                palette.line_highlight_border,
                                0.0,
                                layout.text,
                            );
                        }
                    }
                } else if is_caret_line && sel.is_empty() && doc.extra_selections().is_empty() {
                    frame.rect_clipped(row_rect, palette.active_line, 0.0, layout.text);
                }

                // Git Blame gutter cell (age heatmap bar + grouped author & relative time)
                if let (Some(bg), Some(bl)) = (layout.blame_gutter, blame) {
                    draw_blame_gutter_cell(
                        frame,
                        bl,
                        blame_age_range,
                        hovered_blame_commit,
                        now_secs,
                        line_idx,
                        part == 0,
                        bg,
                        y,
                        lm,
                        palette,
                    );
                }

                // Line number + fold chevron (first visual row of the logical line only)
                if part == 0 {
                    num_buf.clear();
                    use std::fmt::Write as _;
                    let _ = write!(&mut num_buf, "{}", line_idx + 1);
                    let num_w = num_buf.len() as f32 * lm.cell;
                    let num_x = layout.fold_gutter.x - 4.0 - num_w;
                    frame.text(
                        FontKind::Mono,
                        lm.font_size,
                        num_x,
                        y + lm.baseline_offset,
                        &num_buf,
                        if is_highlighted {
                            palette.line_highlight_gutter_text
                        } else if is_caret_line {
                            palette.gutter_active
                        } else {
                            palette.gutter_text
                        },
                        layout.gutter,
                    );

                    if is_foldable {
                        let cx = layout.fold_gutter.x + layout.fold_gutter.w * 0.5;
                        let cy = y + lm.line_height * 0.5;
                        let s = 3.0;
                        let chevron = if is_collapsed {
                            [
                                Stroke::Line(cx - s * 0.45, cy - s, cx + s * 0.55, cy),
                                Stroke::Line(cx + s * 0.55, cy, cx - s * 0.45, cy + s),
                            ]
                        } else {
                            [
                                Stroke::Line(cx - s, cy - s * 0.45, cx, cy + s * 0.55),
                                Stroke::Line(cx, cy + s * 0.55, cx + s, cy - s * 0.45),
                            ]
                        };
                        let chevron_color = if is_collapsed {
                            palette.accent
                        } else {
                            palette.gutter_active
                        };
                        frame.stroke(&chevron, 1.25, chevron_color, layout.gutter);
                    }
                }

                let part_chars = &chars_buf[part_range.clone()];
                let part_start_pos = line_start_pos + part_range.start;
                let part_end_pos = line_start_pos + part_range.end;

                // Search match highlights on this visual row
                draw_line_matches(
                    frame,
                    part_chars,
                    part_start_pos,
                    part_end_pos,
                    search_matches,
                    search_current,
                    part_origin_x,
                    y,
                    lm,
                    tab_width,
                    layout.text,
                    palette,
                );

                // Selection highlights (primary + all extra cursors)
                for s in &all_selections {
                    let sr = s.range();
                    if sr.start < sr.end && sr.end >= part_start_pos && sr.start <= part_end_pos {
                        let from_col = sr.start.saturating_sub(part_start_pos).min(part_chars.len());
                        let to_col = sr.end.saturating_sub(part_start_pos).min(part_chars.len());
                        let x0 = part_origin_x + col_x(part_chars, from_col, tab_width, lm.cell);
                        let mut x1 = part_origin_x + col_x(part_chars, to_col, tab_width, lm.cell);
                        if part + 1 == part_count && sr.end > line_end_pos {
                            x1 += lm.cell * 0.6;
                        }
                        if x1 > x0 {
                            let sel_color = if focused {
                                palette.selection
                            } else {
                                palette.selection_inactive
                            };
                            frame.rect_clipped(
                                Rect::new(x0, y, x1 - x0, lm.line_height),
                                sel_color,
                                0.0,
                                layout.text,
                            );
                        }
                    }
                }

                // Matching bracket boxes on this visual row
                for bp in bracket_positions.into_iter().flatten() {
                    if bp.0 == line_idx && part_range.contains(&bp.1) {
                        let local_col = bp.1 - part_range.start;
                        let bx = part_origin_x + col_x(part_chars, local_col, tab_width, lm.cell);
                        let bw = part_chars
                            .get(local_col)
                            .map_or(lm.cell, |&c| char_cells(c, local_col, tab_width) as f32 * lm.cell);
                        let br = Rect::new(bx, y + 1.0, bw.max(lm.cell), (lm.line_height - 2.0).max(4.0));
                        frame.rect_clipped(br, palette.accent.alpha(0.18), 2.0, layout.text);
                        frame.stroke(
                            &[
                                Stroke::Line(br.x, br.y, br.right(), br.y),
                                Stroke::Line(br.right(), br.y, br.right(), br.bottom()),
                                Stroke::Line(br.right(), br.bottom(), br.x, br.bottom()),
                                Stroke::Line(br.x, br.bottom(), br.x, br.y),
                            ],
                            1.0,
                            palette.accent.alpha(0.55),
                            layout.text,
                        );
                    }
                }

                // Draw syntax-highlighted slice
                let part_preedit = if is_caret_line
                    && !preedit.is_empty()
                    && (part_range.contains(&caret_col)
                        || (part + 1 == part_count && caret_col == part_range.end))
                {
                    Some((caret_col.saturating_sub(part_range.start).min(part_chars.len()), preedit))
                } else {
                    None
                };
                draw_highlighted_slice(
                    frame,
                    &chars_buf,
                    part_range.clone(),
                    &tokens,
                    part_origin_x,
                    y + lm.baseline_offset,
                    lm,
                    tab_width,
                    layout.text,
                    palette,
                    part_preedit,
                );

                // Cmd+Hover link underline
                if let Some((hl_line, ref hl_cols)) = hovered_link
                    && hl_line == line_idx
                {
                    let ov_start = hl_cols.start.max(part_range.start);
                    let ov_end = hl_cols.end.min(part_range.end);
                    if ov_start < ov_end {
                        let ux0 = part_origin_x
                            + col_x(part_chars, ov_start - part_range.start, tab_width, lm.cell);
                        let ux1 = part_origin_x
                            + col_x(part_chars, ov_end - part_range.start, tab_width, lm.cell);
                        if ux1 > ux0 {
                            frame.rect_clipped(
                                Rect::new(ux0, y + lm.baseline_offset + 2.0, ux1 - ux0, 1.0),
                                palette.accent,
                                0.0,
                                layout.text,
                            );
                        }
                    }
                }

                // Inline collapsed-fold pill (`…`) at end of collapsed header line
                if is_collapsed && part + 1 == part_count {
                    let end_x = part_origin_x
                        + col_x(part_chars, part_chars.len(), tab_width, lm.cell)
                        + 6.0;
                    let pill_w = lm.cell * 3.0;
                    let pill_h = (lm.line_height - 4.0).max(12.0);
                    let pill_r = Rect::new(end_x, y + (lm.line_height - pill_h) * 0.5, pill_w, pill_h);
                    frame.rect_clipped(pill_r, palette.accent.alpha(0.16), 3.0, layout.text);
                    frame.text(
                        FontKind::Mono,
                        lm.font_size,
                        end_x + lm.cell * 0.6,
                        y + lm.baseline_offset,
                        "\u{2026}",
                        palette.accent,
                        layout.text,
                    );
                }

                // Inline Git Blame ghost annotation at the end of the active caret line
                if inline_blame_visible
                    && is_caret_line
                    && sel.is_empty()
                    && doc.extra_selections().is_empty()
                    && part + 1 == part_count
                    && !is_collapsed
                    && let Some(bl) = blame
                    && let Some(&cidx) = bl.lines.get(line_idx)
                    && let Some(commit) = bl.commits.get(cidx as usize)
                    && !commit.uncommitted
                {
                    let end_x = part_origin_x
                        + col_x(part_chars, part_chars.len(), tab_width, lm.cell)
                        + lm.cell * 3.0;
                    let avail = layout.text.right() - SCROLLBAR_HIT_W - end_x - 8.0;
                    if avail > 60.0 {
                        let when = format_blame_time(commit.time, now_secs);
                        let ghost = if commit.summary.is_empty() {
                            format!("{}, {}", commit.author, when)
                        } else {
                            format!("{}, {} \u{00B7} {}", commit.author, when, commit.summary)
                        };
                        let ui_size = (lm.font_size - 1.5).max(10.0);
                        let ui_m = frame.metrics(FontKind::Ui, ui_size);
                        let ui_base = y + (lm.line_height + ui_m.ascent - ui_m.descent) * 0.5;
                        let ghost_clip = Rect::new(end_x, y, avail, lm.line_height).intersect(layout.text);
                        frame.text(
                            FontKind::Ui,
                            ui_size,
                            end_x,
                            ui_base,
                            &ghost,
                            palette.gutter_text.alpha(0.75),
                            ghost_clip,
                        );
                    }
                }

                // Carets (primary + all extra cursors)
                for (si, s) in all_selections.iter().enumerate() {
                    let (cl, cc) = doc.text().pos_to_line_col(s.head);
                    if cl != line_idx {
                        continue;
                    }
                    let on_this_part = if let Some(ref b) = breaks {
                        b.row_of(cc.min(line_char_len)) == part
                    } else {
                        part == 0
                    };
                    if !on_this_part {
                        continue;
                    }
                    let local_cc = cc.saturating_sub(part_range.start).min(part_chars.len());
                    let preedit_cells = if si == 0 && !preedit.is_empty() {
                        display_width_str(preedit, tab_width) as f32 * lm.cell
                    } else {
                        0.0
                    };
                    let cx = part_origin_x
                        + col_x(part_chars, local_cc, tab_width, lm.cell)
                        + preedit_cells;
                    let crect = Rect::new(cx, y + 1.0, 2.0, (lm.line_height - 2.0).max(4.0));
                    if si == 0 {
                        caret_rect = Some(crect);
                    }
                    if focused && caret_visible {
                        frame.rect_clipped(crect, palette.caret, 0.5, layout.text);
                    }
                }
            }
        }
    }

    // Sticky Scroll: pin up to 4 enclosing scope headers at top of viewport
    if sticky_scroll && scroll_line >= 1.0 && !doc.is_large() {
        let first_line_visible = doc.folds().line_of_row(first_row);
        let sticky_lines = compute_sticky_lines(doc, first_line_visible, first_row, tab_width);
        if !sticky_lines.is_empty() {
            let sticky_h = sticky_lines.len() as f32 * lm.line_height;
            if let Some(bg) = layout.blame_gutter {
                frame.rect(Rect::new(bg.x, 0.0, bg.w, sticky_h), palette.gutter_bg);
                frame.rect(Rect::new(bg.right(), 0.0, 1.0, sticky_h), palette.divider);
            }
            frame.rect(
                Rect::new(layout.gutter.x, 0.0, layout.gutter.w, sticky_h),
                palette.gutter_bg,
            );
            frame.rect(
                Rect::new(layout.text.x, 0.0, layout.text.w, sticky_h),
                palette.background,
            );
            frame.rect(
                Rect::new(layout.gutter.right(), 0.0, 1.0, sticky_h),
                palette.divider,
            );
            let sticky_text_clip = Rect::new(layout.text.x, 0.0, layout.text.w, sticky_h);
            let sticky_gutter_clip = Rect::new(layout.gutter.x, 0.0, layout.gutter.w, sticky_h);
            let origin_x = layout.text.x + TEXT_PAD - scroll_x;

            for (idx, &sline) in sticky_lines.iter().enumerate() {
                let sy = idx as f32 * lm.line_height;
                if mouse.is_some_and(|(mx, my)| {
                    mx >= layout.gutter.x
                        && mx <= layout.text.right()
                        && my >= sy
                        && my < sy + lm.line_height
                }) {
                    frame.rect_clipped(
                        Rect::new(layout.text.x, sy, layout.text.w, lm.line_height),
                        palette.active_line,
                        0.0,
                        sticky_text_clip,
                    );
                }

                num_buf.clear();
                use std::fmt::Write as _;
                let _ = write!(&mut num_buf, "{}", sline + 1);
                let num_w = num_buf.len() as f32 * lm.cell;
                let num_x = layout.fold_gutter.x - 4.0 - num_w;
                frame.text(
                    FontKind::Mono,
                    lm.font_size,
                    num_x,
                    sy + lm.baseline_offset,
                    &num_buf,
                    palette.gutter_active,
                    sticky_gutter_clip,
                );

                let line_obj = doc.text().line_prefix(sline, MAX_RENDER_BYTES);
                let slice = line_obj.slice();
                let line_str: std::borrow::Cow<'_, str> = match slice.as_str() {
                    Some(s) => std::borrow::Cow::Borrowed(s),
                    None => std::borrow::Cow::Owned(slice.to_string()),
                };
                chars_buf.clear();
                chars_buf.extend(line_str.chars());
                tokens.clear();
                if chars_buf.len() <= MAX_LINE_CHARS {
                    let st = doc
                        .highlight_state(sline, 256)
                        .unwrap_or_else(|| doc.approx_highlight_state(sline));
                    let _ = highlight_line(lang, &chars_buf, st, &mut tokens);
                }
                draw_highlighted_line(
                    frame,
                    &chars_buf,
                    &tokens,
                    origin_x,
                    sy + lm.baseline_offset,
                    lm,
                    tab_width,
                    sticky_text_clip,
                    palette,
                    None,
                );
            }
            // Crisp bottom border separating sticky header from scrolled content
            frame.rect(
                Rect::new(0.0, sticky_h, layout.text.right(), 1.0),
                palette.divider,
            );
        }
    }

    // Code Minimap (bounded O(visible) micro-bar render + viewport slider thumb)
    if let Some(mm) = layout.minimap {
        draw_minimap(
            frame,
            doc,
            mm,
            scroll_line,
            total_rows,
            lm.visible_rows(),
            palette,
            highlighted_lines,
        );
    }

    let sb_right = layout.minimap.map_or(lm.width, |m| m.x);
    draw_vertical_scrollbar(
        frame,
        sb_right,
        lm.height,
        scroll_line,
        total_rows as f64,
        lm.visible_rows(),
        palette,
        highlighted_lines,
    );
    if wrap_cols.is_none() {
        let h_track = Rect::new(
            layout.text.x,
            layout.text.y,
            (layout.text.w - SCROLLBAR_HIT_W).max(0.0),
            layout.text.h,
        );
        draw_horizontal_scrollbar(frame, h_track, scroll_x, max_scroll_x, palette);
    }

    caret_rect
}

/// Computes `(oldest, newest)` commit timestamps (Unix seconds) for Git Blame age heatmap.
fn blame_ages(blame: &Blame) -> (i64, i64) {
    let mut oldest = i64::MAX;
    let mut newest = i64::MIN;
    let mut any = false;
    for c in &blame.commits {
        if !c.uncommitted {
            oldest = oldest.min(c.time);
            newest = newest.max(c.time);
            any = true;
        }
    }
    if any { (oldest, newest) } else { (0, 0) }
}

/// Formats a compact relative age label (matching upstream Winc's blame column).
fn format_blame_time(commit_time: i64, now: i64) -> String {
    let diff = (now - commit_time).max(0);
    if diff < 60 {
        return "now".to_owned();
    }
    if diff < 3600 {
        return format!("{}m", diff / 60);
    }
    if diff < 86_400 {
        return format!("{}h", diff / 3600);
    }
    let days = diff / 86_400;
    if days < 30 {
        return format!("{days}d");
    }
    if days < 365 {
        return format!("{}mo", days / 30);
    }
    format!("{}y", days / 365)
}

/// Renders one row inside the left-hand Git Blame gutter (ported from upstream `gutter.rs`).
#[allow(clippy::too_many_arguments)]
fn draw_blame_gutter_cell(
    frame: &mut Frame<'_>,
    blame: &Blame,
    (oldest, newest): (i64, i64),
    hovered_commit: Option<u32>,
    now_secs: i64,
    line_idx: usize,
    is_first_wrap_part: bool,
    column: Rect,
    y: f32,
    lm: LayoutMetrics,
    palette: &Palette,
) {
    let Some(&index) = blame.lines.get(line_idx) else {
        return;
    };
    let Some(commit) = blame.commits.get(index as usize) else {
        return;
    };
    let strength = if commit.uncommitted || newest == oldest {
        1.0
    } else {
        ((commit.time - oldest) as f32 / (newest - oldest) as f32).clamp(0.0, 1.0)
    };
    let hovered = hovered_commit == Some(index);
    if hovered {
        frame.rect_clipped(
            Rect::new(column.x, y, column.w, lm.line_height),
            palette.active_line,
            0.0,
            column,
        );
    }
    let bar_color = if commit.uncommitted {
        palette.diff_modified.edge
    } else {
        palette.accent.alpha(palette.accent.a * (0.12 + 0.70 * strength))
    };
    frame.rect_clipped(
        Rect::new(column.x + 6.0, y, 3.0, lm.line_height),
        bar_color,
        0.0,
        column,
    );

    if !is_first_wrap_part {
        return;
    }
    // Suppress duplicate author/time labels on contiguous lines from the same commit.
    if let Some(above) = line_idx.checked_sub(1)
        && blame.lines.get(above) == Some(&index)
    {
        return;
    }

    let ui_size = (lm.font_size - 2.0).max(10.0);
    let ui_m = frame.metrics(FontKind::Ui, ui_size);
    let base = y + (lm.line_height + ui_m.ascent - ui_m.descent) * 0.5;
    let (who, who_color) = if commit.uncommitted {
        ("Uncommitted", palette.gutter_text)
    } else if hovered {
        (commit.author.as_str(), palette.syntax_text)
    } else {
        (commit.author.as_str(), palette.gutter_active)
    };
    let when = if commit.uncommitted {
        String::new()
    } else {
        format_blame_time(commit.time, now_secs)
    };
    let when_w = if when.is_empty() {
        0.0
    } else {
        frame.measure(FontKind::Ui, ui_size, &when)
    };
    let when_x = column.right() - 8.0 - when_w;
    let who_x = column.x + 14.0;
    let who_clip = Rect::new(
        who_x,
        y,
        (when_x - 6.0 - who_x).max(0.0),
        lm.line_height,
    )
    .intersect(column);
    if who_clip.w > 4.0 {
        frame.text(FontKind::Ui, ui_size, who_x, base, who, who_color, who_clip);
    }
    if !when.is_empty() {
        let when_color = if hovered {
            palette.gutter_active
        } else {
            palette.gutter_text
        };
        frame.text(FontKind::Ui, ui_size, when_x, base, &when, when_color, column);
    }
}

/// Computes up to 4 enclosing scope lines pinned at the top of the viewport for Sticky Scroll.
pub(crate) fn compute_sticky_lines(
    doc: &mut Document,
    first_visible_line: usize,
    first_row: usize,
    tab_width: usize,
) -> Vec<usize> {
    if first_row == 0 || doc.is_large() {
        return Vec::new();
    }
    let line_count = doc.text().line_count().max(1);
    let total_rows = doc.folds().row_count(line_count).max(1);
    let mut rows = Vec::with_capacity(6);
    for r in first_row..(first_row + 6).min(total_rows) {
        rows.push(doc.folds().line_of_row(r).min(line_count - 1));
    }
    if rows.is_empty() {
        rows.push(first_visible_line.min(line_count - 1));
    }
    let (scopes, _) = doc.sticky_scopes(&rows, false, 4, tab_width);
    scopes
        .into_iter()
        .map(|s| s.start)
        .filter(|&line| doc.folds().row_of(line) < first_row)
        .collect()
}

/// Renders the compact right-side code minimap (2.5pt per visual row, O(visible) bounded).
#[allow(clippy::too_many_arguments)]
fn draw_minimap(
    frame: &mut Frame<'_>,
    doc: &Document,
    mm: Rect,
    scroll_line: f64,
    total_rows: usize,
    visible_rows: f64,
    palette: &Palette,
    highlighted_lines: Option<(usize, usize)>,
) {
    frame.rect(mm, palette.gutter_bg);
    frame.rect(Rect::new(mm.x, mm.y, 1.0, mm.h), palette.divider);

    let row_h = 2.5f32;
    let max_shown = ((mm.h / row_h).floor() as usize).clamp(1, 360);
    let total = total_rows.max(1);
    let max_scroll = (total as f64 - visible_rows).max(0.0);
    let scroll_frac = if max_scroll > 0.0 {
        (scroll_line / max_scroll).clamp(0.0, 1.0)
    } else {
        0.0
    };
    let window_start = if total > max_shown {
        ((total - max_shown) as f64 * scroll_frac).round() as usize
    } else {
        0
    };
    let window_end = (window_start + max_shown).min(total);
    let bar_x0 = mm.x + 5.0;
    let bar_max_w = (mm.w - 9.0).max(8.0);
    let line_count = doc.text().line_count().max(1);

    let bar_color = palette.syntax_text.alpha(if palette.dark { 0.24 } else { 0.20 });
    let hl_color = palette.line_highlight_edge.alpha(0.45);

    for row in window_start..window_end {
        let line_idx = doc.folds().line_of_row(row).min(line_count - 1);
        let my = mm.y + (row - window_start) as f32 * row_h;
        if highlighted_lines.is_some_and(|(s, e)| line_idx >= s && line_idx <= e) {
            frame.rect_clipped(Rect::new(mm.x + 1.0, my, mm.w - 1.0, row_h), hl_color, 0.0, mm);
        }
        let line_obj = doc.text().line_prefix(line_idx, 128);
        let slice = line_obj.slice();
        let line_str: std::borrow::Cow<'_, str> = match slice.as_str() {
            Some(s) => std::borrow::Cow::Borrowed(s),
            None => std::borrow::Cow::Owned(slice.to_string()),
        };
        let mut lead = 0usize;
        let mut content_end = 0usize;
        let mut col = 0usize;
        let mut saw_non_ws = false;
        for ch in line_str.chars().take(100) {
            let w = if ch == '\t' { 4 } else { 1 };
            if !ch.is_whitespace() {
                if !saw_non_ws {
                    lead = col;
                    saw_non_ws = true;
                }
                content_end = col + w;
            }
            col += w;
        }
        if saw_non_ws && content_end > lead {
            let scale_x = bar_max_w / 100.0;
            let bx = bar_x0 + (lead as f32 * scale_x).min(bar_max_w - 4.0);
            let bw = ((content_end - lead) as f32 * scale_x)
                .max(3.0)
                .min((mm.right() - 3.0 - bx).max(0.0));
            if bw > 0.5 {
                frame.rect_clipped(Rect::new(bx, my + 0.5, bw, 1.5), bar_color, 0.5, mm);
            }
        }
    }

    // Viewport slider thumb
    let slider_top = mm.y + ((scroll_line - window_start as f64).max(0.0) as f32 * row_h);
    let slider_h = ((visible_rows as f32) * row_h).clamp(16.0, mm.h);
    let slider = Rect::new(
        mm.x + 1.0,
        slider_top.clamp(mm.y, (mm.bottom() - slider_h).max(mm.y)),
        mm.w - 1.0,
        slider_h,
    );
    frame.rect_clipped(
        slider,
        palette.accent.alpha(if palette.dark { 0.16 } else { 0.14 }),
        0.0,
        mm,
    );
    frame.rect_clipped(
        Rect::new(slider.x, slider.y, slider.w, 1.0),
        palette.accent.alpha(0.35),
        0.0,
        mm,
    );
    frame.rect_clipped(
        Rect::new(slider.x, slider.bottom() - 1.0, slider.w, 1.0),
        palette.accent.alpha(0.35),
        0.0,
        mm,
    );
}

#[allow(clippy::too_many_arguments)]
fn draw_diff_side_by_side(
    frame: &mut Frame<'_>,
    view: &mut DiffView,
    right_doc: Option<&mut Document>,
    lm: LayoutMetrics,
    palette: &Palette,
    tab_width: usize,
    focused: bool,
    caret_visible: bool,
    active_side: usize,
    read_selection: Option<(usize, Selection)>,
    scroll_line: f64,
    scroll_x: f32,
    max_scroll_x: f32,
    preedit: &str,
    search_matches: &[(usize, usize)],
    search_current: Option<(usize, usize)>,
) -> Option<Rect> {
    let left_lines = view.old.text.line_count().max(1);
    let right_lines = view.new.text.line_count().max(1);
    let layout = side_by_side_layout(lm, left_lines, right_lines);

    // Draw gutters and dividers
    frame.rect(layout.left_gutter, palette.gutter_bg);
    frame.rect(
        Rect::new(layout.left_gutter.right(), 0.0, 1.0, lm.height),
        palette.divider,
    );
    frame.rect(layout.ribbon, palette.gutter_bg);
    frame.rect(
        Rect::new(layout.ribbon.x, 0.0, 1.0, lm.height),
        palette.divider,
    );
    frame.rect(
        Rect::new(layout.ribbon.right() - 1.0, 0.0, 1.0, lm.height),
        palette.divider,
    );
    frame.rect(layout.right_gutter, palette.gutter_bg);
    frame.rect(
        Rect::new(layout.right_gutter.right(), 0.0, 1.0, lm.height),
        palette.divider,
    );

    let visible_rows = lm.visible_rows();
    let left_scroll = view.side_scroll(LEFT, scroll_line, visible_rows).max(0.0);
    let right_scroll = view.side_scroll(RIGHT, scroll_line, visible_rows).max(0.0);

    // Draw connecting ribbons between matching hunks
    draw_diff_ribbons(
        frame,
        view,
        layout.ribbon,
        left_scroll,
        right_scroll,
        lm,
        palette,
    );

    // Draw left (Original, read-only)
    let left_sel = read_selection.filter(|(s, _)| *s == LEFT).map(|(_, sel)| sel);
    draw_diff_side_pane(
        frame,
        view,
        LEFT,
        layout.left_gutter,
        layout.left_text,
        left_scroll,
        scroll_x,
        lm,
        palette,
        tab_width,
        focused && active_side == LEFT,
        false,
        left_sel,
        None,
        "",
        &[],
        None,
    );

    // Draw right (Modified, editable when right_doc is present)
    let right_sel = if let Some(doc) = right_doc.as_deref() {
        Some(doc.selection)
    } else {
        read_selection.filter(|(s, _)| *s == RIGHT).map(|(_, sel)| sel)
    };
    let right_editable = right_doc.is_some();
    let caret_rect = draw_diff_side_pane(
        frame,
        view,
        RIGHT,
        layout.right_gutter,
        layout.right_text,
        right_scroll,
        scroll_x,
        lm,
        palette,
        tab_width,
        focused && active_side == RIGHT,
        right_editable && focused && caret_visible && active_side == RIGHT,
        right_sel,
        right_doc.as_deref().map(|d| d.selection.head),
        if active_side == RIGHT { preedit } else { "" },
        search_matches,
        search_current,
    );

    draw_vertical_scrollbar(
        frame,
        lm.width,
        lm.height,
        scroll_line,
        view.scroll_rows().max(1) as f64,
        visible_rows,
        palette,
        None,
    );
    draw_horizontal_scrollbar(frame, layout.left_text, scroll_x, max_scroll_x, palette);
    let right_h_track = Rect::new(
        layout.right_text.x,
        layout.right_text.y,
        (layout.right_text.w - SCROLLBAR_HIT_W).max(0.0),
        layout.right_text.h,
    );
    draw_horizontal_scrollbar(frame, right_h_track, scroll_x, max_scroll_x, palette);

    caret_rect
}

#[allow(clippy::too_many_arguments)]
fn draw_diff_side_pane(
    frame: &mut Frame<'_>,
    view: &mut DiffView,
    side: usize,
    gutter: Rect,
    text_rect: Rect,
    side_scroll: f64,
    scroll_x: f32,
    lm: LayoutMetrics,
    palette: &Palette,
    tab_width: usize,
    pane_focused: bool,
    show_caret: bool,
    selection: Option<Selection>,
    caret_pos: Option<usize>,
    preedit: &str,
    search_matches: &[(usize, usize)],
    search_current: Option<(usize, usize)>,
) -> Option<Rect> {
    let total_rows = view.rows[side].len();
    let first_row = side_scroll.floor().max(0.0) as usize;
    let frac_y = (side_scroll - side_scroll.floor()) as f32 * lm.line_height;
    let visible_count = (lm.height / lm.line_height).ceil() as usize + 2;
    let end_row = (first_row + visible_count).min(total_rows);

    let (sel_start, sel_end) = selection.map_or((0, 0), |s| {
        let r = s.range();
        (r.start, r.end)
    });
    let has_sel = selection.is_some_and(|s| !s.is_empty());
    let (caret_line, caret_col) = match caret_pos {
        Some(pos) => {
            let (l, c) = view.side(side).text.pos_to_line_col(pos);
            (Some(l), c)
        }
        None => (None, 0),
    };

    // Pre-advance highlighter for the first visible line on this side
    if let Some(first_line) = (first_row..end_row).find_map(|r| match view.rows[side][r] {
        SideRow::Line { line, .. } => Some(line),
        SideRow::Fold { .. } => None,
    }) {
        let side_ref = view.side_mut(side);
        let _ = side_ref
            .highlighter
            .state_at(&side_ref.text, first_line, HIGHLIGHT_BUDGET);
    }

    let mut caret_rect = None;
    let mut num_buf = String::with_capacity(16);
    let mut tokens = Vec::with_capacity(64);
    let mut chars_buf = Vec::with_capacity(256);

    for row_idx in first_row..end_row {
        let y = (row_idx - first_row) as f32 * lm.line_height - frac_y;
        let row = view.rows[side][row_idx].clone();

        match row {
            SideRow::Fold { lines, .. } => {
                draw_fold_banner(
                    frame,
                    gutter,
                    text_rect,
                    y,
                    lm,
                    lines.len(),
                    palette,
                );
            }
            SideRow::Line { line, hunk, .. } => {
                let shade = hunk.map(|h| hunk_shade(palette, &view.hunks[h]));
                if let Some(shade) = shade {
                    frame.rect_clipped(
                        Rect::new(text_rect.x, y, text_rect.w, lm.line_height),
                        shade.line,
                        0.0,
                        text_rect,
                    );
                    frame.rect_clipped(
                        Rect::new(text_rect.x, y, DIFF_EDGE_W, lm.line_height),
                        shade.edge,
                        0.0,
                        text_rect,
                    );
                } else if caret_line == Some(line) && !has_sel {
                    frame.rect_clipped(
                        Rect::new(text_rect.x, y, text_rect.w, lm.line_height),
                        palette.active_line,
                        0.0,
                        text_rect,
                    );
                }

                // Gutter line number
                num_buf.clear();
                use std::fmt::Write as _;
                let _ = write!(&mut num_buf, "{}", line + 1);
                let num_w = num_buf.len() as f32 * lm.cell;
                let num_x = gutter.right() - GUTTER_PAD_RIGHT - num_w;
                let num_color = if let Some(shade) = shade {
                    shade.gutter_text
                } else if caret_line == Some(line) {
                    palette.gutter_active
                } else {
                    palette.gutter_text
                };
                frame.text(
                    FontKind::Mono,
                    lm.font_size,
                    num_x,
                    y + lm.baseline_offset,
                    &num_buf,
                    num_color,
                    gutter,
                );

                // Extract line text
                let side_ref = view.side(side);
                let line_start_pos = side_ref.text.line_start(line);
                let line_obj = side_ref.text.line_prefix(line, MAX_RENDER_BYTES);
                let slice = line_obj.slice();
                let line_str: std::borrow::Cow<'_, str> = match slice.as_str() {
                    Some(s) => std::borrow::Cow::Borrowed(s),
                    None => std::borrow::Cow::Owned(slice.to_string()),
                };
                chars_buf.clear();
                chars_buf.extend(line_str.chars());
                let line_char_len = chars_buf.len();
                let line_end_pos = line_start_pos + line_char_len;
                let origin_x = text_rect.x + TEXT_PAD - scroll_x;

                // Inline word-level diff marks
                if let (Some(h_idx), Some(shade)) = (hunk, shade)
                    && let Some(marks) = view.inline.get(h_idx).and_then(|m| m.as_ref())
                {
                    let h = &view.hunks[h_idx];
                    let side_marks = if side == LEFT { &marks.old } else { &marks.new };
                    let h_start = if side == LEFT { h.old.start } else { h.new.start };
                    if let Some(rel) = line.checked_sub(h_start)
                        && let Some(line_marks) = side_marks.get(rel)
                        && !line_marks.is_empty()
                        && !marks_cover_line(&chars_buf, line_marks)
                    {
                        for m in line_marks {
                            let x0 = origin_x + col_x(&chars_buf, m.start.min(line_char_len), tab_width, lm.cell);
                            let x1 = origin_x + col_x(&chars_buf, m.end.min(line_char_len), tab_width, lm.cell);
                            if x1 > x0 {
                                frame.rect_clipped(
                                    Rect::new(x0, y + 1.0, x1 - x0, (lm.line_height - 2.0).max(2.0)),
                                    shade.word,
                                    2.0,
                                    text_rect,
                                );
                            }
                        }
                    }
                }

                // Search match highlights
                if !search_matches.is_empty() {
                    draw_line_matches(
                        frame,
                        &chars_buf,
                        line_start_pos,
                        line_end_pos,
                        search_matches,
                        search_current,
                        origin_x,
                        y,
                        lm,
                        tab_width,
                        text_rect,
                        palette,
                    );
                }

                // Selection highlight
                if has_sel && sel_end >= line_start_pos && sel_start <= line_end_pos {
                    let from_col = sel_start.saturating_sub(line_start_pos).min(line_char_len);
                    let to_col = sel_end.saturating_sub(line_start_pos).min(line_char_len);
                    let x0 = origin_x + col_x(&chars_buf, from_col, tab_width, lm.cell);
                    let mut x1 = origin_x + col_x(&chars_buf, to_col, tab_width, lm.cell);
                    if sel_end > line_end_pos {
                        x1 += lm.cell * 0.6;
                    }
                    if x1 > x0 {
                        let sel_color = if pane_focused {
                            palette.selection
                        } else {
                            palette.selection_inactive
                        };
                        frame.rect_clipped(
                            Rect::new(x0, y, x1 - x0, lm.line_height),
                            sel_color,
                            0.0,
                            text_rect,
                        );
                    }
                }

                // Syntax highlight
                let side_mut = view.side_mut(side);
                let line_state = side_mut
                    .highlighter
                    .state_at(&side_mut.text, line, HIGHLIGHT_BUDGET)
                    .unwrap_or_else(|| side_mut.highlighter.state_near(&side_mut.text, line, 64));
                let lang = side_mut.highlighter.language();
                tokens.clear();
                if chars_buf.len() <= MAX_LINE_CHARS {
                    let _ = highlight_line(lang, &chars_buf, line_state, &mut tokens);
                }

                let is_caret_line = caret_line == Some(line);
                draw_highlighted_line(
                    frame,
                    &chars_buf,
                    &tokens,
                    origin_x,
                    y + lm.baseline_offset,
                    lm,
                    tab_width,
                    text_rect,
                    palette,
                    if is_caret_line && !preedit.is_empty() {
                        Some((caret_col.min(line_char_len), preedit))
                    } else {
                        None
                    },
                );

                // Caret
                if is_caret_line {
                    let preedit_cells = if preedit.is_empty() {
                        0.0
                    } else {
                        display_width_str(preedit, tab_width) as f32 * lm.cell
                    };
                    let cx = origin_x
                        + col_x(&chars_buf, caret_col.min(line_char_len), tab_width, lm.cell)
                        + preedit_cells;
                    let crect = Rect::new(cx, y + 1.0, 2.0, (lm.line_height - 2.0).max(4.0));
                    caret_rect = Some(crect);
                    if show_caret {
                        frame.rect_clipped(crect, palette.caret, 0.5, text_rect);
                    }
                }
            }
        }
    }

    // Draw insertion hairlines for hunks with 0 rows on this side
    for (h_idx, range) in view.hunk_rows[side].iter().enumerate() {
        if range.is_empty() {
            let y = (range.start as f64 - side_scroll) as f32 * lm.line_height;
            if y >= -2.0 && y <= lm.height + 2.0 {
                let shade = hunk_shade(palette, &view.hunks[h_idx]);
                frame.rect_clipped(
                    Rect::new(text_rect.x, y - 0.5, text_rect.w, 1.5),
                    shade.edge,
                    0.0,
                    text_rect,
                );
            }
        }
    }

    caret_rect
}

#[allow(clippy::too_many_arguments)]
fn draw_diff_inline(
    frame: &mut Frame<'_>,
    view: &mut DiffView,
    right_doc: Option<&mut Document>,
    lm: LayoutMetrics,
    palette: &Palette,
    tab_width: usize,
    focused: bool,
    caret_visible: bool,
    active_side: usize,
    read_selection: Option<(usize, Selection)>,
    scroll_line: f64,
    scroll_x: f32,
    max_scroll_x: f32,
    preedit: &str,
    search_matches: &[(usize, usize)],
    search_current: Option<(usize, usize)>,
) -> Option<Rect> {
    let left_lines = view.old.text.line_count().max(1);
    let right_lines = view.new.text.line_count().max(1);
    let layout = inline_diff_layout(lm, left_lines, right_lines);

    frame.rect(
        Rect::new(0.0, 0.0, layout.new_gutter.right(), lm.height),
        palette.gutter_bg,
    );
    frame.rect(
        Rect::new(layout.new_gutter.right(), 0.0, 1.0, lm.height),
        palette.divider,
    );

    let total_rows = view.scroll_rows();
    let first_row = scroll_line.floor().max(0.0) as usize;
    let frac_y = (scroll_line - scroll_line.floor()) as f32 * lm.line_height;
    let visible_count = (lm.height / lm.line_height).ceil() as usize + 2;
    let end_row = (first_row + visible_count).min(total_rows);

    let right_sel = if let Some(doc) = right_doc.as_deref() {
        Some(doc.selection)
    } else {
        read_selection.filter(|(s, _)| *s == RIGHT).map(|(_, sel)| sel)
    };
    let left_sel = read_selection.filter(|(s, _)| *s == LEFT).map(|(_, sel)| sel);
    let right_caret = right_doc.as_deref().map(|d| view.new.text.pos_to_line_col(d.selection.head));

    let mut caret_rect = None;
    let mut num_buf = String::with_capacity(16);
    let mut tokens = Vec::with_capacity(64);
    let mut chars_buf = Vec::with_capacity(256);

    for disp_row in first_row..end_row {
        let Some((side, side_row_idx)) = view.unified_row(disp_row) else {
            break;
        };
        let y = (disp_row - first_row) as f32 * lm.line_height - frac_y;
        let row = view.rows[side][side_row_idx].clone();

        match row {
            SideRow::Fold { lines, .. } => {
                draw_fold_banner(
                    frame,
                    Rect::new(0.0, 0.0, layout.new_gutter.right(), lm.height),
                    Rect::new(layout.sign_col.x, 0.0, lm.width - layout.sign_col.x, lm.height),
                    y,
                    lm,
                    lines.len(),
                    palette,
                );
            }
            SideRow::Line { line, hunk, .. } => {
                let (shade, sign, old_num, new_num) = match hunk {
                    Some(_) if side == LEFT => (Some(palette.diff_deleted), "−", Some(line + 1), None),
                    Some(_) => (Some(palette.diff_added), "+", None, Some(line + 1)),
                    None => {
                        // Unchanged line: find corresponding old line number via hunk offsets
                        let old_l = corresponding_old_line(view, line);
                        (None, " ", Some(old_l + 1), Some(line + 1))
                    }
                };

                let code_band = Rect::new(layout.sign_col.x, y, lm.width - layout.sign_col.x, lm.line_height);
                if let Some(shade) = shade {
                    frame.rect_clipped(code_band, shade.line, 0.0, frame.bounds());
                    frame.rect_clipped(
                        Rect::new(layout.sign_col.x, y, DIFF_EDGE_W, lm.line_height),
                        shade.edge,
                        0.0,
                        frame.bounds(),
                    );
                } else if right_caret.is_some_and(|(cl, _)| cl == line) {
                    frame.rect_clipped(code_band, palette.active_line, 0.0, frame.bounds());
                }

                // Old line number
                if let Some(n) = old_num {
                    num_buf.clear();
                    use std::fmt::Write as _;
                    let _ = write!(&mut num_buf, "{n}");
                    let nx = layout.old_gutter.right() - 8.0 - num_buf.len() as f32 * lm.cell;
                    frame.text(
                        FontKind::Mono,
                        lm.font_size,
                        nx,
                        y + lm.baseline_offset,
                        &num_buf,
                        shade.map_or(palette.gutter_text, |s| s.gutter_text),
                        layout.old_gutter,
                    );
                }
                // New line number
                if let Some(n) = new_num {
                    num_buf.clear();
                    use std::fmt::Write as _;
                    let _ = write!(&mut num_buf, "{n}");
                    let nx = layout.new_gutter.right() - 8.0 - num_buf.len() as f32 * lm.cell;
                    frame.text(
                        FontKind::Mono,
                        lm.font_size,
                        nx,
                        y + lm.baseline_offset,
                        &num_buf,
                        shade.map_or(palette.gutter_text, |s| s.gutter_text),
                        layout.new_gutter,
                    );
                }
                // Sign column
                if sign != " " {
                    frame.text(
                        FontKind::Mono,
                        lm.font_size,
                        layout.sign_col.x + 6.0,
                        y + lm.baseline_offset,
                        sign,
                        shade.map_or(palette.gutter_text, |s| s.gutter_text),
                        layout.sign_col,
                    );
                }

                // Line content
                let side_ref = view.side(side);
                let line_start_pos = side_ref.text.line_start(line);
                let line_obj = side_ref.text.line_prefix(line, MAX_RENDER_BYTES);
                let slice = line_obj.slice();
                let line_str: std::borrow::Cow<'_, str> = match slice.as_str() {
                    Some(s) => std::borrow::Cow::Borrowed(s),
                    None => std::borrow::Cow::Owned(slice.to_string()),
                };
                chars_buf.clear();
                chars_buf.extend(line_str.chars());
                let line_char_len = chars_buf.len();
                let line_end_pos = line_start_pos + line_char_len;
                let origin_x = layout.text.x + 4.0 - scroll_x;

                // Inline word-level marks
                if let (Some(h_idx), Some(shade)) = (hunk, shade)
                    && let Some(marks) = view.inline.get(h_idx).and_then(|m| m.as_ref())
                {
                    let h = &view.hunks[h_idx];
                    let side_marks = if side == LEFT { &marks.old } else { &marks.new };
                    let h_start = if side == LEFT { h.old.start } else { h.new.start };
                    if let Some(rel) = line.checked_sub(h_start)
                        && let Some(line_marks) = side_marks.get(rel)
                        && !line_marks.is_empty()
                        && !marks_cover_line(&chars_buf, line_marks)
                    {
                        for m in line_marks {
                            let x0 = origin_x + col_x(&chars_buf, m.start.min(line_char_len), tab_width, lm.cell);
                            let x1 = origin_x + col_x(&chars_buf, m.end.min(line_char_len), tab_width, lm.cell);
                            if x1 > x0 {
                                frame.rect_clipped(
                                    Rect::new(x0, y + 1.0, x1 - x0, (lm.line_height - 2.0).max(2.0)),
                                    shade.word,
                                    2.0,
                                    layout.text,
                                );
                            }
                        }
                    }
                }

                // Search highlights (on RIGHT / unchanged lines)
                if side == RIGHT && !search_matches.is_empty() {
                    draw_line_matches(
                        frame,
                        &chars_buf,
                        line_start_pos,
                        line_end_pos,
                        search_matches,
                        search_current,
                        origin_x,
                        y,
                        lm,
                        tab_width,
                        layout.text,
                        palette,
                    );
                }

                // Selection highlight
                let active_sel = if side == RIGHT { right_sel } else { left_sel };
                if let Some(sel) = active_sel
                    && !sel.is_empty()
                {
                    let sel_range = sel.range();
                    let (sel_start, sel_end) = (sel_range.start, sel_range.end);
                    if sel_end >= line_start_pos && sel_start <= line_end_pos {
                        let from_col = sel_start.saturating_sub(line_start_pos).min(line_char_len);
                        let to_col = sel_end.saturating_sub(line_start_pos).min(line_char_len);
                        let x0 = origin_x + col_x(&chars_buf, from_col, tab_width, lm.cell);
                        let mut x1 = origin_x + col_x(&chars_buf, to_col, tab_width, lm.cell);
                        if sel_end > line_end_pos {
                            x1 += lm.cell * 0.6;
                        }
                        if x1 > x0 {
                            let sel_color = if focused && active_side == side {
                                palette.selection
                            } else {
                                palette.selection_inactive
                            };
                            frame.rect_clipped(
                                Rect::new(x0, y, x1 - x0, lm.line_height),
                                sel_color,
                                0.0,
                                layout.text,
                            );
                        }
                    }
                }

                // Syntax highlight
                let side_mut = view.side_mut(side);
                let line_state = side_mut
                    .highlighter
                    .state_at(&side_mut.text, line, HIGHLIGHT_BUDGET)
                    .unwrap_or_else(|| side_mut.highlighter.state_near(&side_mut.text, line, 64));
                let lang = side_mut.highlighter.language();
                tokens.clear();
                if chars_buf.len() <= MAX_LINE_CHARS {
                    let _ = highlight_line(lang, &chars_buf, line_state, &mut tokens);
                }

                let is_caret_line = side == RIGHT && right_caret.is_some_and(|(cl, _)| cl == line);
                let caret_col = right_caret.map_or(0, |(_, c)| c);
                draw_highlighted_line(
                    frame,
                    &chars_buf,
                    &tokens,
                    origin_x,
                    y + lm.baseline_offset,
                    lm,
                    tab_width,
                    layout.text,
                    palette,
                    if is_caret_line && !preedit.is_empty() {
                        Some((caret_col.min(line_char_len), preedit))
                    } else {
                        None
                    },
                );

                if is_caret_line {
                    let preedit_cells = if preedit.is_empty() {
                        0.0
                    } else {
                        display_width_str(preedit, tab_width) as f32 * lm.cell
                    };
                    let cx = origin_x
                        + col_x(&chars_buf, caret_col.min(line_char_len), tab_width, lm.cell)
                        + preedit_cells;
                    let crect = Rect::new(cx, y + 1.0, 2.0, (lm.line_height - 2.0).max(4.0));
                    caret_rect = Some(crect);
                    if focused && caret_visible && right_doc.is_some() && active_side == RIGHT {
                        frame.rect_clipped(crect, palette.caret, 0.5, layout.text);
                    }
                }
            }
        }
    }

    draw_vertical_scrollbar(
        frame,
        lm.width,
        lm.height,
        scroll_line,
        total_rows.max(1) as f64,
        lm.visible_rows(),
        palette,
        None,
    );
    let inline_h_track = Rect::new(
        layout.text.x,
        layout.text.y,
        (layout.text.w - SCROLLBAR_HIT_W).max(0.0),
        layout.text.h,
    );
    draw_horizontal_scrollbar(frame, inline_h_track, scroll_x, max_scroll_x, palette);

    caret_rect
}

/// Maps an unchanged line index in `view.new` back to its line index in `view.old`.
fn corresponding_old_line(view: &DiffView, new_line: usize) -> usize {
    let mut delta: isize = 0;
    for h in &view.hunks {
        if h.new.end <= new_line {
            delta += h.old.len() as isize - h.new.len() as isize;
        } else {
            break;
        }
    }
    (new_line as isize + delta).max(0) as usize
}

fn draw_diff_ribbons(
    frame: &mut Frame<'_>,
    view: &DiffView,
    ribbon: Rect,
    left_scroll: f64,
    right_scroll: f64,
    lm: LayoutMetrics,
    palette: &Palette,
) {
    let lh = lm.line_height;
    let x0 = ribbon.x + 1.0;
    let x1 = ribbon.right() - 1.0;

    for (i, hunk) in view.hunks.iter().enumerate() {
        let lr = &view.hunk_rows[LEFT][i];
        let rr = &view.hunk_rows[RIGHT][i];
        let ly0 = (lr.start as f64 - left_scroll) as f32 * lh;
        let ly1 = ((lr.end as f64 - left_scroll) as f32 * lh).max(ly0 + 1.5);
        let ry0 = (rr.start as f64 - right_scroll) as f32 * lh;
        let ry1 = ((rr.end as f64 - right_scroll) as f32 * lh).max(ry0 + 1.5);

        if ly1.max(ry1) < -4.0 || ly0.min(ry0) > lm.height + 4.0 {
            continue;
        }

        let shade = hunk_shade(palette, hunk);
        let pts = [(x0, ly0), (x1, ry0), (x1, ry1), (x0, ly1)];
        frame.polygon(&pts, shade.ribbon, ribbon);
    }
}

fn draw_fold_banner(
    frame: &mut Frame<'_>,
    gutter: Rect,
    text_rect: Rect,
    y: f32,
    lm: LayoutMetrics,
    hidden_count: usize,
    palette: &Palette,
) {
    let g_band = Rect::new(gutter.x, y, gutter.w, lm.line_height);
    let t_band = Rect::new(text_rect.x, y, text_rect.w, lm.line_height);
    frame.rect_clipped(g_band, palette.fold_bg, 0.0, gutter);
    frame.rect_clipped(t_band, palette.fold_bg, 0.0, text_rect);
    frame.rect_clipped(
        Rect::new(text_rect.x, y, text_rect.w, 1.0),
        palette.fold_border,
        0.0,
        text_rect,
    );
    frame.rect_clipped(
        Rect::new(text_rect.x, y + lm.line_height - 1.0, text_rect.w, 1.0),
        palette.fold_border,
        0.0,
        text_rect,
    );
    frame.text(
        FontKind::Mono,
        lm.ui_font_size,
        gutter.x + GUTTER_PAD_LEFT,
        y + lm.baseline_offset,
        "···",
        palette.fold_text,
        gutter,
    );
    let label = format!("⋯  {hidden_count} unchanged lines (click to expand)");
    frame.text(
        FontKind::Ui,
        lm.ui_font_size,
        text_rect.x + TEXT_PAD,
        y + lm.baseline_offset,
        &label,
        palette.fold_text,
        text_rect,
    );
}

fn hunk_shade(palette: &Palette, hunk: &winc_core::diff::LineHunk) -> DiffShade {
    if hunk.old.is_empty() {
        palette.diff_added
    } else if hunk.new.is_empty() {
        palette.diff_deleted
    } else {
        palette.diff_modified
    }
}

#[allow(clippy::too_many_arguments)]
fn draw_line_matches(
    frame: &mut Frame<'_>,
    chars: &[char],
    line_start_pos: usize,
    line_end_pos: usize,
    matches: &[(usize, usize)],
    current: Option<(usize, usize)>,
    origin_x: f32,
    y: f32,
    lm: LayoutMetrics,
    tab_width: usize,
    clip: Rect,
    palette: &Palette,
) {
    if matches.is_empty() {
        return;
    }
    let start_idx = matches.partition_point(|&(_, end)| end <= line_start_pos);
    for &(m_start, m_end) in &matches[start_idx..] {
        if m_start > line_end_pos {
            break;
        }
        let from_col = m_start.saturating_sub(line_start_pos).min(chars.len());
        let to_col = m_end.saturating_sub(line_start_pos).min(chars.len());
        if to_col <= from_col {
            continue;
        }
        let x0 = origin_x + col_x(chars, from_col, tab_width, lm.cell);
        let x1 = origin_x + col_x(chars, to_col, tab_width, lm.cell);
        let is_active = current == Some((m_start, m_end));
        let color = if is_active {
            palette.search_current
        } else {
            palette.search_match
        };
        let pill = Rect::new(
            x0,
            y + 1.0,
            (x1 - x0).max(2.0),
            (lm.line_height - 2.0).max(2.0),
        );
        frame.rect_clipped(pill, color, 2.0, clip);
        if is_active {
            let bw = 1.25f32;
            let border = palette.search_current_border;
            frame.rect(
                Rect::new(pill.x + 1.0, pill.y, (pill.w - 2.0).max(0.0), bw).intersect(clip),
                border,
            );
            frame.rect(
                Rect::new(pill.x + 1.0, pill.bottom() - bw, (pill.w - 2.0).max(0.0), bw)
                    .intersect(clip),
                border,
            );
            frame.rect(
                Rect::new(pill.x, pill.y + 1.0, bw, (pill.h - 2.0).max(0.0)).intersect(clip),
                border,
            );
            frame.rect(
                Rect::new(pill.right() - bw, pill.y + 1.0, bw, (pill.h - 2.0).max(0.0))
                    .intersect(clip),
                border,
            );
        }
    }
}

/// Draws a single line of syntax-highlighted characters (and optional IME preedit at `preedit_col`).
#[allow(clippy::too_many_arguments)]
fn draw_highlighted_slice(
    frame: &mut Frame<'_>,
    full_chars: &[char],
    col_range: Range<usize>,
    tokens: &[Token],
    origin_x: f32,
    baseline: f32,
    lm: LayoutMetrics,
    tab_width: usize,
    clip: Rect,
    palette: &Palette,
    preedit: Option<(usize, &str)>,
) {
    if col_range.start == 0 && col_range.end == full_chars.len() {
        draw_highlighted_line(
            frame, full_chars, tokens, origin_x, baseline, lm, tab_width, clip, palette, preedit,
        );
        return;
    }
    let slice_chars = &full_chars[col_range.clone()];
    let mut cell = 0usize;
    let mut tok_idx = 0usize;
    let clip_left = clip.x;
    let clip_right = clip.right();

    while tok_idx < tokens.len() && tokens[tok_idx].end <= col_range.start {
        tok_idx += 1;
    }

    let draw_preedit_at = |frame: &mut Frame<'_>, cell: &mut usize, pre: &str| {
        let start_x = origin_x + *cell as f32 * lm.cell;
        let width_cells = display_width_str(pre, tab_width);
        let w = width_cells as f32 * lm.cell;
        let top = baseline - lm.baseline_offset;
        frame.rect_clipped(
            Rect::new(start_x, top, w, lm.line_height),
            palette.preedit_bg,
            0.0,
            clip,
        );
        for c in pre.chars() {
            let cw = char_cells(c, *cell, tab_width);
            let x = origin_x + *cell as f32 * lm.cell;
            if x + (cw as f32 * lm.cell) >= clip_left && x <= clip_right && c != '\t' && c != ' ' {
                frame.cell_char(
                    FontKind::Mono,
                    lm.font_size,
                    x,
                    baseline,
                    lm.cell,
                    cw,
                    c,
                    palette.syntax_text,
                    clip,
                );
            }
            *cell += cw;
        }
    };

    for (local_i, &ch) in slice_chars.iter().enumerate() {
        let abs_i = col_range.start + local_i;
        if let Some((pre_col, pre_str)) = preedit
            && local_i == pre_col
        {
            draw_preedit_at(frame, &mut cell, pre_str);
        }
        while tok_idx < tokens.len() && tokens[tok_idx].end <= abs_i {
            tok_idx += 1;
        }
        let color = if tok_idx < tokens.len()
            && abs_i >= tokens[tok_idx].start
            && abs_i < tokens[tok_idx].end
        {
            palette.token(tokens[tok_idx].kind)
        } else {
            palette.syntax_text
        };
        let cw = char_cells(ch, cell, tab_width);
        let x = origin_x + cell as f32 * lm.cell;
        if x + (cw as f32 * lm.cell) >= clip_left && x <= clip_right && ch != '\t' && ch != ' ' {
            frame.cell_char(
                FontKind::Mono,
                lm.font_size,
                x,
                baseline,
                lm.cell,
                cw,
                ch,
                color,
                clip,
            );
        }
        cell += cw;
    }

    if let Some((pre_col, pre_str)) = preedit
        && pre_col >= slice_chars.len()
    {
        draw_preedit_at(frame, &mut cell, pre_str);
    }
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn draw_highlighted_line(
    frame: &mut Frame<'_>,
    chars: &[char],
    tokens: &[Token],
    origin_x: f32,
    baseline: f32,
    lm: LayoutMetrics,
    tab_width: usize,
    clip: Rect,
    palette: &Palette,
    preedit: Option<(usize, &str)>,
) {
    let mut cell = 0usize;
    let mut tok_idx = 0usize;
    let clip_left = clip.x;
    let clip_right = clip.right();

    let draw_preedit_at = |frame: &mut Frame<'_>, cell: &mut usize, pre: &str| {
        let start_x = origin_x + *cell as f32 * lm.cell;
        let width_cells = display_width_str(pre, tab_width);
        let w = width_cells as f32 * lm.cell;
        let top = baseline - lm.baseline_offset;
        frame.rect_clipped(
            Rect::new(start_x, top, w, lm.line_height),
            palette.preedit_bg,
            0.0,
            clip,
        );
        for c in pre.chars() {
            let cw = char_cells(c, *cell, tab_width);
            let x = origin_x + *cell as f32 * lm.cell;
            if x + (cw as f32 * lm.cell) >= clip_left && x <= clip_right && c != '\t' && c != ' ' {
                frame.cell_char(
                    FontKind::Mono,
                    lm.font_size,
                    x,
                    baseline,
                    lm.cell,
                    cw,
                    c,
                    palette.syntax_text,
                    clip,
                );
            }
            *cell += cw;
        }
        frame.rect_clipped(
            Rect::new(start_x, top + lm.line_height - 2.0, w, 1.5),
            palette.preedit_underline,
            0.0,
            clip,
        );
    };

    for (col, &ch) in chars.iter().enumerate() {
        if let Some((pcol, pre)) = preedit
            && col == pcol
        {
            draw_preedit_at(frame, &mut cell, pre);
        }

        while tok_idx < tokens.len() && tokens[tok_idx].end <= col {
            tok_idx += 1;
        }
        let color = if tok_idx < tokens.len() && tokens[tok_idx].start <= col {
            palette.token(tokens[tok_idx].kind)
        } else {
            palette.syntax_text
        };

        let cw = char_cells(ch, cell, tab_width);
        let x = origin_x + cell as f32 * lm.cell;
        if x > clip_right {
            break;
        }
        if x + (cw as f32 * lm.cell) >= clip_left && ch != '\t' && ch != ' ' {
            frame.cell_char(
                FontKind::Mono,
                lm.font_size,
                x,
                baseline,
                lm.cell,
                cw,
                ch,
                color,
                clip,
            );
        }
        cell += cw;
    }

    if let Some((pcol, pre)) = preedit
        && pcol >= chars.len()
    {
        draw_preedit_at(frame, &mut cell, pre);
    }
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn draw_vertical_scrollbar(
    frame: &mut Frame<'_>,
    width: f32,
    height: f32,
    scroll: f64,
    total_rows: f64,
    visible_rows: f64,
    palette: &Palette,
    highlighted_lines: Option<(usize, usize)>,
) {
    if total_rows <= visible_rows || height < 24.0 {
        return;
    }
    let track_h = height - 8.0;
    let max_scroll = (total_rows - visible_rows).max(1.0);
    let ratio = (visible_rows / total_rows).clamp(0.0, 1.0) as f32;
    let thumb_h = (track_h * ratio).max(28.0).min(track_h);
    let frac = (scroll / max_scroll).clamp(0.0, 1.0) as f32;
    let thumb_y = 4.0 + frac * (track_h - thumb_h);
    let thumb_x = width - SCROLLBAR_THUMB_W - 3.0;

    if palette.scrollbar_track.a > 0.0 {
        frame.rect(
            Rect::new(width - SCROLLBAR_HIT_W, 0.0, SCROLLBAR_HIT_W, height),
            palette.scrollbar_track,
        );
    }
    if let Some((start, end)) = highlighted_lines {
        let start_frac = (start as f64 / total_rows).clamp(0.0, 1.0) as f32;
        let end_frac = ((end + 1) as f64 / total_rows).clamp(start_frac as f64, 1.0) as f32;
        let marker_y = 4.0 + start_frac * track_h;
        let marker_h = ((end_frac - start_frac) * track_h).max(4.0).min(track_h);
        frame.rounded(
            Rect::new(thumb_x, marker_y, SCROLLBAR_THUMB_W, marker_h),
            palette.line_highlight_edge.alpha(0.75),
            SCROLLBAR_THUMB_W * 0.5,
        );
    }
    frame.rounded(
        Rect::new(thumb_x, thumb_y, SCROLLBAR_THUMB_W, thumb_h),
        palette.scrollbar_thumb,
        SCROLLBAR_THUMB_W * 0.5,
    );
}

pub(crate) fn draw_horizontal_scrollbar(
    frame: &mut Frame<'_>,
    track: Rect,
    scroll_x: f32,
    max_scroll_x: f32,
    palette: &Palette,
) {
    if max_scroll_x <= 0.5 || track.w < 24.0 || track.h < 24.0 {
        return;
    }
    let inner_w = (track.w - 8.0).max(1.0);
    let content_w = track.w + max_scroll_x;
    let ratio = (track.w / content_w).clamp(0.0, 1.0);
    let thumb_w = (inner_w * ratio).max(28.0).min(inner_w);
    let frac = (scroll_x / max_scroll_x).clamp(0.0, 1.0);
    let thumb_x = track.x + 4.0 + frac * (inner_w - thumb_w);
    let thumb_y = track.bottom() - SCROLLBAR_THUMB_W - 3.0;

    frame.rounded(
        Rect::new(thumb_x, thumb_y, thumb_w, SCROLLBAR_THUMB_W),
        palette.scrollbar_thumb,
        SCROLLBAR_THUMB_W * 0.5,
    );
}

/// Computes the display cell width of a character iterator (respecting tabs and wide glyphs).
pub fn chars_display_cells<I: Iterator<Item = char>>(chars: I, tab_width: usize) -> usize {
    let mut cells = 0usize;
    for ch in chars {
        cells += char_cells(ch, cells, tab_width);
    }
    cells
}

/// Computes the maximum horizontal scroll offset for `widest_cells` inside a text pane.
///
/// Returns `0.0` when all visible lines fit inside the available pane width (eliminating
/// unintended horizontal wiggle on trackpads). When content overflows, stops cleanly after
/// the longest visible line with 4 cells of breathing room.
pub fn horizontal_scroll_limit(
    widest_cells: usize,
    text_width: f32,
    left_pad: f32,
    right_inset: f32,
    cell: f32,
) -> f32 {
    let avail = (text_width - left_pad - right_inset).max(0.0);
    let content = widest_cells as f32 * cell;
    if content <= avail {
        0.0
    } else {
        (content - avail + cell * 4.0).max(0.0)
    }
}

/// Computes the maximum horizontal scroll offset for the visible lines of a single-file document.
pub fn file_max_scroll_x(doc: &Document, lm: LayoutMetrics, tab_width: usize) -> f32 {
    let line_count = doc.text().line_count().max(1);
    let layout = file_layout(lm, line_count);
    let first_line = doc.scroll_line.max(0.0).floor() as usize;
    let visible_count = (lm.height / lm.line_height).ceil() as usize + 2;
    let end_line = (first_line + visible_count).min(line_count);

    let mut widest = 0usize;
    for line_idx in first_line..end_line {
        let obj = doc.text().line_prefix(line_idx, MAX_RENDER_BYTES);
        let cells = chars_display_cells(obj.slice().chars().take(MAX_LINE_CHARS), tab_width);
        if cells > widest {
            widest = cells;
        }
    }
    horizontal_scroll_limit(widest, layout.text.w, TEXT_PAD, SCROLLBAR_HIT_W, lm.cell)
}

/// Computes the maximum horizontal scroll offset for the visible rows of a diff view
/// (matching upstream Winc's shared horizontal scroll across both panes).
pub fn diff_max_scroll_x(
    view: &DiffView,
    layout_mode: DiffLayout,
    scroll_line: f64,
    lm: LayoutMetrics,
    tab_width: usize,
) -> f32 {
    let left_lines = view.old.text.line_count().max(1);
    let right_lines = view.new.text.line_count().max(1);
    let visible_count = (lm.height / lm.line_height).ceil() as usize + 2;

    match layout_mode {
        DiffLayout::SideBySide => {
            let sbs = side_by_side_layout(lm, left_lines, right_lines);
            let visible_rows = lm.visible_rows();
            let measure_side = |side: usize| -> usize {
                let side_scroll = view.side_scroll(side, scroll_line, visible_rows).max(0.0);
                let first_row = side_scroll.floor() as usize;
                let end_row = (first_row + visible_count).min(view.rows[side].len());
                let side_ref = view.side(side);
                let mut widest = 0usize;
                for row in &view.rows[side][first_row..end_row] {
                    if let SideRow::Line { line, .. } = *row
                        && line < side_ref.text.line_count()
                    {
                        let obj = side_ref.text.line_prefix(line, MAX_RENDER_BYTES);
                        let cells = chars_display_cells(
                            obj.slice().chars().take(MAX_LINE_CHARS),
                            tab_width,
                        );
                        if cells > widest {
                            widest = cells;
                        }
                    }
                }
                widest
            };
            let left_max = horizontal_scroll_limit(
                measure_side(LEFT),
                sbs.left_text.w,
                TEXT_PAD,
                0.0,
                lm.cell,
            );
            let right_max = horizontal_scroll_limit(
                measure_side(RIGHT),
                sbs.right_text.w,
                TEXT_PAD,
                SCROLLBAR_HIT_W,
                lm.cell,
            );
            left_max.max(right_max)
        }
        DiffLayout::Inline => {
            let il = inline_diff_layout(lm, left_lines, right_lines);
            let total_rows = view.scroll_rows();
            let first_row = scroll_line.max(0.0).floor() as usize;
            let end_row = (first_row + visible_count).min(total_rows);
            let mut widest = 0usize;
            for disp_row in first_row..end_row {
                let Some((side, side_row_idx)) = view.unified_row(disp_row) else {
                    break;
                };
                if let Some(SideRow::Line { line, .. }) = view.rows[side].get(side_row_idx) {
                    let side_ref = view.side(side);
                    if *line < side_ref.text.line_count() {
                        let obj = side_ref.text.line_prefix(*line, MAX_RENDER_BYTES);
                        let cells = chars_display_cells(
                            obj.slice().chars().take(MAX_LINE_CHARS),
                            tab_width,
                        );
                        if cells > widest {
                            widest = cells;
                        }
                    }
                }
            }
            horizontal_scroll_limit(widest, il.text.w, 4.0, SCROLLBAR_HIT_W, lm.cell)
        }
    }
}

/// Returns the horizontal pixel offset (relative to line origin) of character column `col`.
pub fn col_x(chars: &[char], col: usize, tab_width: usize, cell: f32) -> f32 {
    let mut cells = 0usize;
    for &c in chars.iter().take(col) {
        cells += char_cells(c, cells, tab_width);
    }
    cells as f32 * cell
}

/// Converts a horizontal pixel offset (relative to line origin) into a character column index.
pub fn x_to_col(chars: &[char], px: f32, tab_width: usize, cell: f32) -> usize {
    if px <= 0.0 {
        return 0;
    }
    let mut cells = 0usize;
    for (i, &c) in chars.iter().enumerate() {
        let cw = char_cells(c, cells, tab_width);
        let mid = (cells as f32 + cw as f32 * 0.5) * cell;
        if px < mid {
            return i;
        }
        cells += cw;
    }
    chars.len()
}

pub fn display_width_str(s: &str, tab_width: usize) -> usize {
    let mut cells = 0usize;
    for c in s.chars() {
        if c == '\t' {
            cells += tab_width - (cells % tab_width);
        } else {
            cells += c.width().unwrap_or(1);
        }
    }
    cells
}

/// Computes the vertical scrollbar thumb range `(thumb_y, thumb_h)` for hit-testing.
pub fn scrollbar_thumb(
    height: f32,
    scroll: f64,
    total_rows: f64,
    visible_rows: f64,
) -> Option<(f32, f32)> {
    if total_rows <= visible_rows || height < 24.0 {
        return None;
    }
    let track_h = height - 8.0;
    let max_scroll = (total_rows - visible_rows).max(1.0);
    let ratio = (visible_rows / total_rows).clamp(0.0, 1.0) as f32;
    let thumb_h = (track_h * ratio).max(28.0).min(track_h);
    let frac = (scroll / max_scroll).clamp(0.0, 1.0) as f32;
    let thumb_y = 4.0 + frac * (track_h - thumb_h);
    Some((thumb_y, thumb_h))
}

/// Helper to read a line of `DiffSide` safely for hit-testing.
pub fn diff_side_line_chars(side: &DiffSide, line: usize) -> Vec<char> {
    if line >= side.text.line_count() {
        return Vec::new();
    }
    let obj = side.text.line_prefix(line, MAX_RENDER_BYTES);
    obj.slice().chars().collect()
}

/// Helper to read a line of `Document` safely for hit-testing.
pub fn doc_line_chars(doc: &Document, line: usize) -> Vec<char> {
    if line >= doc.text().line_count() {
        return Vec::new();
    }
    let obj = doc.text().line_prefix(line, MAX_RENDER_BYTES);
    obj.slice().chars().collect()
}

pub(crate) fn sync_preview_with_doc(preview: &mut PreviewState, doc: &Document) {
    let rev = doc.revision;
    let Some(rope) = doc.text().rope() else {
        return;
    };
    match preview {
        PreviewState::Markdown(md) => {
            if !md.read_only_converted {
                let text = rope.to_string();
                md.sync_source(&text, rev);
            }
        }
        PreviewState::Picture(pic) => {
            if pic.is_svg {
                let text = rope.to_string();
                pic.sync_svg_source(&text, rev);
            }
        }
        PreviewState::Table(tbl) => {
            if tbl.is_delimited {
                let text = rope.to_string();
                tbl.sync_delimited_source(&text, rev);
            }
        }
        PreviewState::Pdf(_) => {}
    }
}

fn draw_preview(
    frame: &mut Frame<'_>,
    preview: &mut PreviewState,
    area: Rect,
    font_size: f32,
    palette: &Palette,
    mouse: Option<(f32, f32)>,
    markdown_search: &MarkdownSearchSpec,
) {
    match preview {
        PreviewState::Markdown(md) => {
            md.render(frame, area, font_size, palette, mouse, markdown_search);
        }
        PreviewState::Picture(pic) => {
            pic.render(frame, area, palette);
        }
        PreviewState::Table(tbl) => {
            tbl.render(frame, area, font_size, palette);
        }
        PreviewState::Pdf(pdf_prev) => {
            pdf_prev.render(frame, area, palette);
        }
    }
}

/// Keep unused import warning away if Range is needed by callers.
#[allow(dead_code)]
fn _keep_range(_: Range<usize>) {}
