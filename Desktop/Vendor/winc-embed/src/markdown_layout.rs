//! Strict-width Markdown block layout wrapper around unmodified `winc-typeset`.
//!
//! Upstream `winc-typeset` keeps `Desktop/Vendor/winc` pristine (zero local patches),
//! but several block types can exceed the active reading column width:
//! - `Block::Table` lets columns expand up to `width` each (plus optional bleed),
//!   so a 1-long-column + N-short-column table overflows horizontally and overlaps
//!   left-margin TOC bars.
//! - `Block::Code { lang: "mermaid" }` stops shrinking after 6 passes.
//! - `Block::Math` stops shrinking at `0.5 * base`.
//! - Inline math (`Style::MATH`) inside prose/table cells never shrinks.
//!
//! This module intercepts tables (including tables nested inside quotes, lists,
//! footnotes, and `<details>`) with sqrt-weighted water-filling column sizing
//! and enforces strict `[x, x + width]` bounds on diagrams, display math, and
//! inline math.

use std::hash::Hash;
use std::sync::Arc;

use winc_preview::markdown::{Alert, Align, Block, IMAGE_MARK, Inline, Item as ListItem, Run, Style};
use winc_render::{Color, Faux, FontKind, Rect, Stroke};
use winc_typeset::{
    Cx, DETAILS, Env, ImageSlot, Item, Out, SCROLL_BAR_ROOM, Scroller, margins, memo_key,
};

/// Table font size relative to body text (matches upstream `winc-typeset`).
const TABLE_TEXT: f32 = 0.875;
/// Rounded corner radius of table outer frames (matches upstream `winc-typeset`).
const TABLE_RADIUS: f32 = 6.0;
/// Minimum horizontal cell padding when a table has many columns in a tight pane.
const MIN_TABLE_PAD_X: f32 = 4.0;
/// Maximum allowed shrink ratio when fitting overflowing diagrams/math to column width.
const MIN_SCALE_FACTOR: f32 = 0.05;
/// Margin tolerance (logical pixels) before triggering strict-width scaling.
const WIDTH_EPS: f32 = 0.5;
/// Spacing ratio between adjacent list items (matches upstream `winc-typeset`).
const LIST_GAP: f32 = 0.25;

/// Lays out a Markdown block strictly bounded within `[x, x + width]`, returning
/// the laid-out height in logical pixels.
///
/// Only tables (and containers holding tables) are intercepted with custom
/// layout; all other blocks delegate to upstream `cx.block(...)` followed by
/// a lightweight strict-width enforcement pass for diagrams, display math, and
/// overflowing inline math.
pub(crate) fn layout_block_strict(
    cx: &mut Cx<'_, '_>,
    block: &Block,
    x: f32,
    y: f32,
    width: f32,
    env: Env,
    out: &mut Out,
) -> f32 {
    let width = width.max(1.0);
    let first_item = out.items.len();
    let first_scroll = out.scrolls.len();

    let mut height = match block {
        Block::Table(aligns, rows, head) => {
            return layout_table_strict(cx, aligns, rows, *head, x, y, width, env, out);
        }
        Block::Quote(alert, inner) if blocks_contain_table(inner) => {
            layout_quote_strict(cx, *alert, inner, x, y, width, env, out)
        }
        Block::List(start, items) if list_contains_table(items) => {
            layout_list_strict(cx, *start, items, x, y, width, env, out)
        }
        Block::Footnote(label, inner) if blocks_contain_table(inner) => {
            layout_footnote_strict(cx, label, inner, x, y, width, env, out)
        }
        Block::Details {
            open,
            summary,
            blocks: inner,
        } if blocks_contain_table(inner) => {
            let id = next_toggle_id(cx, block);
            layout_details_strict(cx, id, *open, summary, inner, x, y, width, env, out)
        }
        _ => cx.block(block, x, y, width, env, out).height,
    };

    // Enforce strict horizontal bounds on non-scrolled items emitted by upstream.
    if out.scrolls.len() == first_scroll {
        match block {
            Block::Code { lang, .. } if lang == "mermaid" => {
                height = constrain_diagram_width(&mut out.items[first_item..], x, y, width, height);
            }
            Block::Math(..) => {
                height = constrain_math_block_width(&mut out.items[first_item..], x, y, width, height);
            }
            _ => {
                constrain_inline_overflow(&mut out.items[first_item..], x, width);
            }
        }
    }

    height
}

fn blocks_contain_table(blocks: &[Block]) -> bool {
    blocks.iter().any(block_contains_table)
}

fn list_contains_table(items: &[ListItem]) -> bool {
    items.iter().any(|item| blocks_contain_table(&item.blocks))
}

fn block_contains_table(block: &Block) -> bool {
    match block {
        Block::Table(..) => true,
        Block::Quote(_, inner) | Block::Footnote(_, inner) | Block::Details { blocks: inner, .. } => {
            blocks_contain_table(inner)
        }
        Block::List(_, items) => list_contains_table(items),
        Block::Paragraph(_)
        | Block::Heading(..)
        | Block::Code { .. }
        | Block::Math(..)
        | Block::Rule(_) => false,
    }
}

fn layout_blocks_strict(
    cx: &mut Cx<'_, '_>,
    blocks: &[Block],
    x: f32,
    y: f32,
    width: f32,
    env: Env,
    out: &mut Out,
) -> f32 {
    let mut top = y;
    let mut below: Option<f32> = None;
    for block in blocks {
        let (margin_top, margin_bottom) = margins(block, cx.base, env.depth > 0);
        if let Some(prev_bottom) = below {
            top += prev_bottom.max(margin_top);
        }
        let laid_h = layout_block_strict(cx, block, x, top, width, env, out);
        top += laid_h;
        below = Some(margin_bottom);
    }
    top - y
}

fn flow_with_baseline(
    cx: &mut Cx<'_, '_>,
    block: &Block,
    x: f32,
    y: f32,
    width: f32,
    env: Env,
    out: &mut Out,
) -> (f32, Option<f32>) {
    let first_item = out.items.len();
    let height = layout_block_strict(cx, block, x, y, width, env, out);
    let baseline = out.items[first_item..].iter().find_map(|item| match item {
        Item::Text { baseline, span: Some(_), .. } => Some(*baseline),
        _ => None,
    });
    (height, baseline)
}

fn alert_color(dark: bool, alert: Alert) -> Color {
    let (light, night) = match alert {
        Alert::Note => (0x0969da, 0x4493f8),
        Alert::Tip => (0x1a7f37, 0x3fb950),
        Alert::Important => (0x8250df, 0xab7df8),
        Alert::Warning => (0x9a6700, 0xd29922),
        Alert::Caution => (0xd1242f, 0xf85149),
    };
    Color::hex(if dark { night } else { light })
}

fn border_color(cx: &Cx<'_, '_>) -> Color {
    cx.colors.text.alpha(if cx.dark { 0.2 } else { 0.16 })
}

fn table_head_color(cx: &Cx<'_, '_>) -> Color {
    cx.colors.text.alpha(if cx.dark { 0.06 } else { 0.04 })
}

fn table_frame_color(cx: &Cx<'_, '_>) -> Color {
    cx.colors.text.alpha(if cx.dark { 0.14 } else { 0.11 })
}

fn table_line_color(cx: &Cx<'_, '_>) -> Color {
    cx.colors.text.alpha(if cx.dark { 0.09 } else { 0.07 })
}

fn make_bold_inline(inline: &Inline) -> Inline {
    let mut cloned = inline.clone();
    if cloned.runs.is_empty() && !cloned.text.is_empty() {
        cloned.runs.push(Run {
            end: cloned.text.len(),
            style: Style {
                flags: Style::STRONG,
                link: 0,
            },
        });
    } else {
        for run in &mut cloned.runs {
            run.style.flags |= Style::STRONG;
        }
    }
    cloned
}

fn layout_quote_strict(
    cx: &mut Cx<'_, '_>,
    alert: Option<Alert>,
    blocks: &[Block],
    x: f32,
    y: f32,
    width: f32,
    env: Env,
    out: &mut Out,
) -> f32 {
    let base = cx.base;
    let bar = (base * 0.25).round();
    let inner_x = x + bar + base;
    let room = (width - bar - base).max(1.0);
    let (bar_color, inner_env) = match alert {
        Some(alert) => (alert_color(cx.dark, alert), env),
        None => (
            border_color(cx),
            Env {
                color: cx.colors.muted,
                ..env
            },
        ),
    };
    let mut top = y;
    if let Some(alert) = alert {
        let title = match alert {
            Alert::Note => "Note",
            Alert::Tip => "Tip",
            Alert::Important => "Important",
            Alert::Warning => "Warning",
            Alert::Caution => "Caution",
        };
        let inline = make_bold_inline(&Inline {
            text: title.to_owned(),
            runs: vec![Run {
                end: title.len(),
                style: Style::default(),
            }],
            ..Inline::default()
        });
        let title_env = Env {
            color: bar_color,
            ..env
        };
        let title_flow = cx.block(&Block::Paragraph(inline), inner_x, top, room, title_env, out);
        top += title_flow.height + base * 0.25;
    }
    let inner_h = layout_blocks_strict(cx, blocks, inner_x, top, room, inner_env, out);
    let height = top + inner_h - y;
    out.items.push(Item::Fill {
        rect: Rect::new(x, y, bar, height),
        color: bar_color,
        radius: 0.0,
    });
    height
}

fn layout_list_strict(
    cx: &mut Cx<'_, '_>,
    start: Option<u64>,
    items: &[ListItem],
    x: f32,
    y: f32,
    width: f32,
    env: Env,
    out: &mut Out,
) -> f32 {
    let base = cx.base;
    let indent = base * 2.0;
    let content_x = x + indent;
    let room = (width - indent).max(1.0);
    let inner_env = Env {
        depth: env.depth + 1,
        ..env
    };
    let mut top = y;

    for (i, item) in items.iter().enumerate() {
        if i > 0 {
            top += base * LIST_GAP;
        }
        let (item_x, item_room) = if item.bare {
            (x, width)
        } else {
            (content_x, room)
        };
        let mut item_baseline = None;
        let mut below: Option<f32> = None;
        let mut item_top = top;
        for (bi, blk) in item.blocks.iter().enumerate() {
            let (mt, mb) = margins(blk, base, inner_env.depth > 0);
            if let Some(pb) = below {
                item_top += pb.max(mt);
            }
            let (fh, bl) = flow_with_baseline(cx, blk, item_x, item_top, item_room, inner_env, out);
            if bi == 0 {
                item_baseline = bl;
            }
            item_top += fh;
            below = Some(mb);
        }
        let flow_h = item_top - top;

        match (item.task, start) {
            _ if item.bare => {}
            (Some(checked), _) => {
                let size = (base * 0.85).round();
                let line_mid = item_baseline.map_or(top + base * 0.75, |b| b - base * 0.35);
                out.items.push(Item::Check {
                    rect: Rect::new(
                        content_x - size - base * 0.45,
                        line_mid - size / 2.0,
                        size,
                        size,
                    ),
                    checked,
                    source: u32::try_from(item.task_source).unwrap_or(u32::MAX),
                });
            }
            (None, Some(start_num)) => {
                let marker = format!("{}.", start_num + i as u64);
                emit_marker(cx, &marker, content_x, top, item_baseline, env.color, &mut out.items);
            }
            (None, None) => {
                emit_bullet(base, content_x, top, item_baseline, env, &mut out.items);
            }
        }

        top += flow_h.max(if item.blocks.is_empty() {
            base * 1.5
        } else {
            0.0
        });
    }

    top - y
}

fn layout_footnote_strict(
    cx: &mut Cx<'_, '_>,
    label: &str,
    blocks: &[Block],
    x: f32,
    y: f32,
    width: f32,
    env: Env,
    out: &mut Out,
) -> f32 {
    let base = cx.base;
    let inner_env = Env {
        color: cx.colors.muted,
        ..env
    };
    let indent = base * 2.0;
    out.anchors.push((format!("fn-{label}"), y));
    let room = (width - indent).max(1.0);
    let mut item_baseline = None;
    let mut top = y;
    let mut below: Option<f32> = None;
    for (i, blk) in blocks.iter().enumerate() {
        let (mt, mb) = margins(blk, base, inner_env.depth > 0);
        if let Some(pb) = below {
            top += pb.max(mt);
        }
        let (fh, bl) = flow_with_baseline(cx, blk, x + indent, top, room, inner_env, out);
        if i == 0 {
            item_baseline = bl;
        }
        top += fh;
        below = Some(mb);
    }
    let marker = format!("{label}.");
    emit_marker(cx, &marker, x + indent, y, item_baseline, inner_env.color, &mut out.items);
    top - y
}

fn next_toggle_id(cx: &mut Cx<'_, '_>, block: &Block) -> u64 {
    let base = memo_key(|h| block.hash(h));
    let repeat = cx.repeat;
    let n = cx.toggles.entry(base).or_default();
    let id = memo_key(|h| (base, repeat, *n).hash(h));
    *n += 1;
    id
}

#[allow(clippy::too_many_arguments)]
fn layout_details_strict(
    cx: &mut Cx<'_, '_>,
    id: u64,
    open: bool,
    summary: &Inline,
    blocks: &[Block],
    x: f32,
    y: f32,
    width: f32,
    env: Env,
    out: &mut Out,
) -> f32 {
    let base = cx.base;
    let open = open != cx.toggled.contains(&id);
    let indent = (base * 1.25).round();
    let room = (width - indent).max(1.0);
    let first_item = out.items.len();
    let sum_flow = cx.block(&Block::Paragraph(summary.clone()), x + indent, y, room, env, out);
    let sum_baseline = out.items[first_item..].iter().find_map(|item| match item {
        Item::Text { baseline, span: Some(_), .. } => Some(*baseline),
        _ => None,
    });
    let arrow = if open { "▾" } else { "▸" };
    emit_marker(cx, arrow, x + indent, y, sum_baseline, env.color, &mut out.items);
    // Append full-row toggle link after inline summary links so real links take priority.
    out.items.push(Item::Link {
        rect: Rect::new(x, y, width, sum_flow.height),
        url: format!("{DETAILS}{id:x}").into(),
    });
    if !open {
        return sum_flow.height;
    }
    let top = y + sum_flow.height + base * 0.5;
    let inner_h = layout_blocks_strict(cx, blocks, x, top, width, env, out);
    top + inner_h - y
}

fn emit_marker(
    cx: &mut Cx<'_, '_>,
    marker: &str,
    content_x: f32,
    y: f32,
    baseline: Option<f32>,
    color: Color,
    out: &mut Vec<Item>,
) {
    let size = cx.base;
    let baseline = baseline.unwrap_or_else(|| {
        let m = cx.frame.metrics(FontKind::Prose, size);
        y + (size * 1.5 - m.ascent - m.descent) / 2.0 + m.ascent
    });
    let w = cx.frame.measure(FontKind::Prose, size, marker);
    out.push(Item::Text {
        x: content_x - size * 0.4 - w,
        baseline,
        text: marker.into(),
        font: FontKind::Prose,
        faux: Faux::default(),
        size,
        color,
        span: None,
    });
}

fn emit_bullet(
    base: f32,
    content_x: f32,
    top: f32,
    baseline: Option<f32>,
    env: Env,
    out: &mut Vec<Item>,
) {
    let mid = baseline.map_or(top + base * 0.75, |b| b - base * 0.35);
    let cx = content_x - base * 0.75;
    let color = env.color;
    match env.depth {
        0 => {
            let r = base * 0.17;
            out.push(Item::Fill {
                rect: Rect::new(cx - r, mid - r, r * 2.0, r * 2.0),
                color,
                radius: r,
            });
        }
        1 => {
            let r = base * 0.16;
            out.push(Item::path(
                vec![Stroke::Circle(cx, mid, r)],
                (base * 0.08).max(1.0),
                color,
            ));
        }
        _ => {
            let side = base * 0.3;
            out.push(Item::Fill {
                rect: Rect::new(cx - side / 2.0, mid - side / 2.0, side, side),
                color,
                radius: 1.0,
            });
        }
    }
}

// ============================================================================
// Strict-Width Table Layout
// ============================================================================

#[allow(clippy::too_many_arguments)]
fn layout_table_strict(
    cx: &mut Cx<'_, '_>,
    aligns: &[Align],
    rows: &[Vec<Inline>],
    head: bool,
    x: f32,
    y: f32,
    width: f32,
    env: Env,
    out: &mut Out,
) -> f32 {
    let table_base = (cx.base * TABLE_TEXT).round().max(9.0);
    let default_pad_x = (table_base * 0.8125).round();
    let pad_y = (table_base * 0.5).round();
    let cols = rows
        .iter()
        .map(Vec::len)
        .max()
        .unwrap_or(0)
        .max(aligns.len());
    if cols == 0 {
        return 0.0;
    }

    let first_item = out.items.len();
    let budget = (width - 1.0).max(1.0);

    // Measure natural (unwrapped) text widths for every column (excluding padding).
    let mut max_text = vec![0.0f32; cols];
    for (r, row) in rows.iter().enumerate() {
        let is_head = head && r == 0;
        for (c, cell) in row.iter().enumerate() {
            let w = measure_cell_natural_width(cx, cell, table_base, is_head);
            max_text[c] = max_text[c].max(w);
        }
    }

    // Choose horizontal cell padding: keep upstream spacing when comfortable, and
    // tighten smoothly for dense multi-column tables before falling back to scroll.
    let min_char_w = table_base * 0.9;
    let max_sum_default: f32 = max_text.iter().map(|w| w + default_pad_x * 2.0).sum();
    let pad_x = if max_sum_default <= budget {
        default_pad_x
    } else {
        let avail_for_pad = (budget - (cols as f32) * min_char_w) / (2.0 * cols as f32);
        avail_for_pad.clamp(MIN_TABLE_PAD_X, default_pad_x).floor()
    };

    let max_cols: Vec<f32> = max_text.iter().map(|w| (w + pad_x * 2.0).ceil()).collect();
    let min_usable: Vec<f32> = max_cols
        .iter()
        .map(|&m| m.min((pad_x * 2.0 + min_char_w).ceil()).max(1.0))
        .collect();

    let (widths, needs_scroll) = fit_column_widths(&min_usable, &max_cols, budget);
    let total: f32 = widths.iter().sum::<f32>() + 1.0;

    let saved_base = cx.base;
    cx.base = table_base;

    let mut top = y;
    let mut lines = vec![top];
    let head_bg = table_head_color(cx);
    let line_color = table_line_color(cx);
    let frame_color = table_frame_color(cx);

    for (r, row) in rows.iter().enumerate() {
        let row_start = out.items.len();
        let is_head = head && r == 0;
        let mut cell_x = x;
        let mut row_h = 0.0f32;

        for (c, &col_w) in widths.iter().enumerate() {
            if let Some(cell) = row.get(c) {
                let cell_room = (col_w - pad_x * 2.0).max(1.0);
                let align = aligns.get(c).copied().unwrap_or(Align::None);
                let mut prepared = if is_head {
                    make_bold_inline(cell)
                } else {
                    cell.clone()
                };
                prepared.align = align;

                let cell_first = out.items.len();
                let flow = cx.block(
                    &Block::Paragraph(prepared),
                    cell_x + pad_x,
                    top + pad_y,
                    cell_room,
                    env,
                    out,
                );
                // Strictly contain any unbreakable cell item (e.g. long inline math)
                // so it never paints into the neighboring column.
                constrain_inline_overflow(&mut out.items[cell_first..], cell_x + pad_x, cell_room);

                row_h = row_h.max(flow.height);
            }
            cell_x += col_w;
        }

        let row_h = row_h.max(table_base * 1.5) + pad_y * 2.0;
        if is_head {
            out.items.insert(
                row_start,
                Item::Corners {
                    rect: Rect::new(x, top, total, row_h),
                    color: head_bg,
                    radii: [TABLE_RADIUS, TABLE_RADIUS, 0.0, 0.0],
                },
            );
        }
        top += row_h;
        lines.push(top);
    }

    cx.base = saved_base;

    for &line_y in &lines[1..lines.len().saturating_sub(1)] {
        out.items.push(Item::Fill {
            rect: Rect::new(x + 1.0, line_y, (total - 2.0).max(0.0), 1.0),
            color: line_color,
            radius: 0.0,
        });
    }
    let table_h = top - y + 1.0;
    out.items.push(Item::path(
        rounded_frame(Rect::new(x, y, total, table_h), TABLE_RADIUS),
        1.0,
        frame_color,
    ));
    out.items.push(Item::Table {
        rect: Rect::new(x, y, total, table_h),
        align: None,
        cols: widths.into(),
        rows: lines.windows(2).map(|w| w[1] - w[0]).collect(),
    });

    let mut height = table_h;
    if needs_scroll && total > width + WIDTH_EPS {
        // Only reached for extreme column counts that physically cannot fit
        // 1 character + minimal padding per column. Keep the viewport strictly
        // clamped to `[x, x + width]` (no bleed).
        height += SCROLL_BAR_ROOM;
        out.scrolls.push(Scroller {
            items: u32::try_from(first_item).unwrap_or(u32::MAX)
                ..u32::try_from(out.items.len()).unwrap_or(u32::MAX),
            rect: Rect::new(x, y, width, height),
            content: total,
        });
    }

    height
}

/// Allocates column widths strictly within `budget` using sqrt-weighted water-filling
/// with natural-max capping: short columns keep their natural width so wide prose
/// columns absorb wrapping instead of forcing horizontal overflow.
///
/// Returns `(widths, needs_scroll)`. `needs_scroll` is only `true` when the sum of
/// minimum usable column widths exceeds `budget`.
pub(crate) fn fit_column_widths(min_usable: &[f32], max_cols: &[f32], budget: f32) -> (Vec<f32>, bool) {
    let n = max_cols.len();
    if n == 0 {
        return (Vec::new(), false);
    }
    let budget = budget.max(1.0);
    let sum_max: f32 = max_cols.iter().sum();
    if sum_max <= budget {
        return (max_cols.to_vec(), false);
    }
    let sum_min: f32 = min_usable.iter().sum();
    if sum_min > budget {
        return (min_usable.iter().map(|v| v.ceil().max(1.0)).collect(), true);
    }

    let mut locked = vec![false; n];
    let mut assigned = vec![0.0f32; n];
    let mut remaining = budget;

    for _ in 0..n {
        let weight_sum: f32 = (0..n)
            .filter(|&i| !locked[i])
            .map(|i| max_cols[i].max(1.0).sqrt())
            .sum();
        if weight_sum <= 0.0 {
            break;
        }
        let mut changed = false;
        for i in 0..n {
            if locked[i] {
                continue;
            }
            let share = remaining * (max_cols[i].max(1.0).sqrt() / weight_sum);
            if share >= max_cols[i] {
                assigned[i] = max_cols[i];
                remaining -= assigned[i];
                locked[i] = true;
                changed = true;
            } else if share <= min_usable[i] {
                assigned[i] = min_usable[i];
                remaining -= assigned[i];
                locked[i] = true;
                changed = true;
            }
        }
        if !changed {
            for i in 0..n {
                if !locked[i] {
                    assigned[i] = remaining * (max_cols[i].max(1.0).sqrt() / weight_sum);
                }
            }
            break;
        }
    }

    // Floor to whole pixels, then distribute leftover pixels to the largest fractional
    // remainders (staying within each column's natural max) so sum(widths) <= budget.
    let target = budget.floor().max(n as f32);
    let mut floored: Vec<f32> = assigned
        .iter()
        .enumerate()
        .map(|(i, &v)| v.floor().max(min_usable[i].min(target)).min(max_cols[i].ceil()))
        .collect();
    let mut sum: f32 = floored.iter().sum();

    if sum > target {
        let mut excess = (sum - target).ceil() as usize;
        let mut order: Vec<usize> = (0..n).collect();
        order.sort_by(|&a, &b| floored[b].total_cmp(&floored[a]));
        while excess > 0 {
            let mut reduced = false;
            for &i in &order {
                if excess == 0 {
                    break;
                }
                if floored[i] > min_usable[i].floor().max(1.0) {
                    floored[i] -= 1.0;
                    excess -= 1;
                    reduced = true;
                }
            }
            if !reduced {
                break;
            }
        }
    } else {
        let mut leftover = (target - sum).floor() as usize;
        if leftover > 0 {
            let mut order: Vec<usize> = (0..n).collect();
            order.sort_by(|&a, &b| {
                let fa = assigned[a] - assigned[a].floor();
                let fb = assigned[b] - assigned[b].floor();
                fb.total_cmp(&fa)
            });
            while leftover > 0 {
                let mut added = false;
                for &i in &order {
                    if leftover == 0 {
                        break;
                    }
                    if floored[i] + 1.0 <= max_cols[i].ceil() {
                        floored[i] += 1.0;
                        sum += 1.0;
                        leftover -= 1;
                        added = true;
                    }
                }
                if !added || sum >= target {
                    break;
                }
            }
        }
    }

    (floored, false)
}

/// Fast natural (unwrapped) width measurement for a table cell.
/// Falls back to an isolated paragraph measurement only when a cell contains
/// inline math or images.
fn measure_cell_natural_width(
    cx: &mut Cx<'_, '_>,
    inline: &Inline,
    table_base: f32,
    is_head: bool,
) -> f32 {
    if inline.text.is_empty() {
        return 0.0;
    }
    let has_complex = inline.text.contains(IMAGE_MARK)
        || inline.runs.iter().any(|r| r.style.has(Style::MATH));

    if has_complex {
        let saved_text = std::mem::take(&mut cx.text);
        let saved_chars = cx.chars;
        let saved_base = cx.base;
        let saved_wanted = std::mem::take(&mut cx.wanted);
        cx.base = table_base;
        let mut probe = if is_head {
            make_bold_inline(inline)
        } else {
            inline.clone()
        };
        probe.align = Align::Left;
        let mut tmp_out = Out::default();
        let env = Env {
            color: cx.colors.text,
            depth: 0,
        };
        let _ = cx.block(&Block::Paragraph(probe), 0.0, 0.0, 10_000.0, env, &mut tmp_out);
        let max_x = tmp_out
            .items
            .iter()
            .map(|item| item.span_x().1)
            .fold(0.0f32, f32::max);
        cx.text = saved_text;
        cx.chars = saved_chars;
        cx.base = saved_base;
        cx.wanted = saved_wanted;
        return max_x;
    }

    let mut line_w = 0.0f32;
    let mut max_line_w = 0.0f32;
    let mut images_idx = 0usize;
    for (range, style) in inline.runs() {
        let code = style.has(Style::CODE);
        let small = style.has(Style::SMALL);
        let script = style.has(Style::NOTE) || style.has(Style::SUP) || style.has(Style::SUB);
        let size = if code || small {
            table_base * 0.85
        } else if script {
            table_base * 0.75
        } else {
            table_base
        };
        let font = if code {
            FontKind::Mono
        } else {
            FontKind::Prose
        };
        let faux = Faux {
            bold: !code && (is_head || style.has(Style::STRONG)),
            italic: style.has(Style::EMPHASIS),
        };
        if code {
            line_w += size * 0.8;
        }
        let slice = &inline.text[range];
        let mut parts = slice.split('\n').peekable();
        while let Some(part) = parts.next() {
            if !part.is_empty() {
                if part.contains(IMAGE_MARK) {
                    for ch in part.chars() {
                        if ch == IMAGE_MARK {
                            if let Some(img) = inline.images.get(images_idx) {
                                images_idx += 1;
                                if let Some(path) = (cx.image_path)(&img.url)
                                    && let Some(ImageSlot::Ready {
                                        width, density, ..
                                    }) = cx.images.get(&path)
                                {
                                    line_w += (*width as f32 / (*density).max(1) as f32).max(1.0);
                                }
                            }
                        } else {
                            line_w += cx.frame.advance_faux(font, faux, size, ch);
                        }
                    }
                } else {
                    line_w += cx.frame.measure_faux(font, faux, size, part);
                }
            }
            if parts.peek().is_some() {
                max_line_w = max_line_w.max(line_w);
                line_w = 0.0;
            }
        }
    }
    max_line_w.max(line_w)
}

fn rounded_frame(rect: Rect, radius: f32) -> Vec<Stroke> {
    use std::f32::consts::{FRAC_PI_2, PI};
    let (l, t) = (rect.x + 0.5, rect.y + 0.5);
    let (r, b) = (rect.right() - 0.5, rect.bottom() - 0.5);
    let k = radius.min((r - l) / 2.0).min((b - t) / 2.0).max(0.0);
    vec![
        Stroke::Line(l + k, t, r - k, t),
        Stroke::Line(r, t + k, r, b - k),
        Stroke::Line(r - k, b, l + k, b),
        Stroke::Line(l, b - k, l, t + k),
        Stroke::Arc(l + k, t + k, k, -PI, -FRAC_PI_2),
        Stroke::Arc(r - k, t + k, k, -FRAC_PI_2, 0.0),
        Stroke::Arc(r - k, b - k, k, 0.0, FRAC_PI_2),
        Stroke::Arc(l + k, b - k, k, FRAC_PI_2, PI),
    ]
}

// ============================================================================
// Strict-Width Post-Passes for Diagrams, Display Math, and Inline Overflow
// ============================================================================

/// Uniformly scales an overflowing Mermaid diagram so its rendered geometry fits
/// strictly within `[x, x + width]`, keeping any trailing `Item::Code` bounds synced.
fn constrain_diagram_width(items: &mut [Item], x: f32, y: f32, width: f32, orig_h: f32) -> f32 {
    let mut min_x = f32::MAX;
    let mut max_x = f32::MIN;
    let mut max_y = y;

    for item in items.iter() {
        if matches!(item, Item::Code { .. }) {
            continue;
        }
        let (l, r) = item.span_x();
        let (_, b) = item.span_y();
        min_x = min_x.min(l);
        max_x = max_x.max(r);
        max_y = max_y.max(b);
    }
    let diag_w = max_x - min_x;
    if !diag_w.is_finite() {
        return orig_h;
    }
    if diag_w <= width + WIDTH_EPS {
        // Still shift back inside `[x, x + width]` if upstream left it protruding.
        let shift_x = if min_x < x - WIDTH_EPS {
            x - min_x
        } else if max_x > x + width + WIDTH_EPS {
            (x + width) - max_x
        } else {
            return orig_h;
        };
        for item in items.iter_mut() {
            if let Item::Code { rect, .. } = item {
                *rect = Rect::new(x, y, width, rect.h);
                continue;
            }
            scale_item_uniform(item, 0.0, 0.0, shift_x, 0.0, 1.0);
        }
        return orig_h;
    }

    let scale = (width / diag_w).clamp(MIN_SCALE_FACTOR, 1.0);
    let mut new_max_y = y;
    for item in items.iter_mut() {
        if let Item::Code { rect, .. } = item {
            *rect = Rect::new(x, y, width, (rect.h * scale).max(1.0));
            continue;
        }
        scale_item_uniform(item, min_x, y, x, y, scale);
        new_max_y = new_max_y.max(item.span_y().1);
    }
    (new_max_y - y).max((orig_h * scale).max(1.0))
}

/// Uniformly scales an overflowing display math block (`$$...$$`) so it fits
/// strictly within `[x, x + width]` while preserving vertical centering and `Item::Spot`.
fn constrain_math_block_width(items: &mut [Item], x: f32, y: f32, width: f32, orig_h: f32) -> f32 {
    let mut min_x = f32::MAX;
    let mut max_x = f32::MIN;
    for item in items.iter() {
        if matches!(item, Item::Spot { .. }) {
            continue;
        }
        let (l, r) = item.span_x();
        min_x = min_x.min(l);
        max_x = max_x.max(r);
    }
    let math_w = max_x - min_x;
    if !math_w.is_finite() || math_w <= width + WIDTH_EPS || (min_x >= x - WIDTH_EPS && max_x <= x + width + WIDTH_EPS) {
        return orig_h;
    }

    let scale = (width / math_w).clamp(MIN_SCALE_FACTOR, 1.0);
    let mut new_max_y = y;
    for item in items.iter_mut() {
        if matches!(item, Item::Spot { .. }) {
            continue;
        }
        scale_item_uniform(item, min_x, y, x, y, scale);
        new_max_y = new_max_y.max(item.span_y().1);
    }
    let new_h = (new_max_y - y + 4.0).max(16.0);
    for item in items.iter_mut() {
        if let Item::Spot { rect, .. } = item {
            *rect = Rect::new(x, y, width, new_h);
        }
    }
    new_h
}

/// Scales any overflowing inline math group (marked by a trailing `Item::Spot`)
/// so it fits strictly inside `[x, x + width]`.
fn constrain_inline_overflow(items: &mut [Item], x: f32, width: f32) {
    let right_limit = x + width;
    let mut i = 0;
    while i < items.len() {
        let spot_rect = match &items[i] {
            Item::Spot { rect, .. } if rect.w > 0.0 && rect.right() > right_limit + WIDTH_EPS => *rect,
            _ => {
                i += 1;
                continue;
            }
        };
        let avail = (right_limit - spot_rect.x).max(1.0);
        let scale = (avail / spot_rect.w).clamp(MIN_SCALE_FACTOR, 1.0);
        // Scale only items belonging to this inline math formula (contained within
        // `spot_rect`), avoiding touching preceding prose text on the same line.
        let anchor_y = spot_rect.y + spot_rect.h * 0.5;
        let mut j = i;
        while j > 0 {
            j -= 1;
            if matches!(items[j], Item::Spot { .. }) {
                break;
            }
            if matches!(items[j], Item::Link { .. }) {
                continue;
            }
            let (l, r) = items[j].span_x();
            let (t, b) = items[j].span_y();
            let contained = l >= spot_rect.x - 1.0
                && r <= spot_rect.right() + 1.0
                && t >= spot_rect.y - 2.0
                && b <= spot_rect.bottom() + 2.0;
            if contained {
                scale_item_uniform(&mut items[j], spot_rect.x, anchor_y, spot_rect.x, anchor_y, scale);
            }
        }
        if let Item::Spot { rect, .. } = &mut items[i] {
            scale_rect_uniform(rect, spot_rect.x, anchor_y, spot_rect.x, anchor_y, scale);
        }
        i += 1;
    }
}

fn scale_rect_uniform(rect: &mut Rect, sx: f32, sy: f32, dx: f32, dy: f32, s: f32) {
    rect.x = dx + (rect.x - sx) * s;
    rect.y = dy + (rect.y - sy) * s;
    rect.w *= s;
    rect.h *= s;
}

fn scale_item_uniform(item: &mut Item, sx: f32, sy: f32, dx: f32, dy: f32, s: f32) {
    match item {
        Item::Text {
            x,
            baseline,
            size,
            span,
            ..
        } => {
            *x = dx + (*x - sx) * s;
            *baseline = dy + (*baseline - sy) * s;
            *size *= s;
            if let Some(sp) = span {
                let scaled: Vec<f32> = sp.advances.iter().map(|a| a * s).collect();
                sp.advances = scaled.into();
            }
        }
        Item::Fill { rect, radius, .. } => {
            scale_rect_uniform(rect, sx, sy, dx, dy, s);
            *radius *= s;
        }
        Item::Corners { rect, radii, .. } => {
            scale_rect_uniform(rect, sx, sy, dx, dy, s);
            for r in radii.iter_mut() {
                *r *= s;
            }
        }
        Item::Image { rect, .. }
        | Item::Link { rect, .. }
        | Item::Spot { rect, .. }
        | Item::Check { rect, .. }
        | Item::Code { rect, .. } => {
            scale_rect_uniform(rect, sx, sy, dx, dy, s);
        }
        Item::Table {
            rect, cols, rows, ..
        } => {
            scale_rect_uniform(rect, sx, sy, dx, dy, s);
            *cols = cols.iter().map(|c| c * s).collect::<Vec<_>>().into();
            *rows = rows.iter().map(|r| r * s).collect::<Vec<_>>().into();
        }
        Item::Path {
            rect,
            strokes,
            width,
            ..
        } => {
            scale_rect_uniform(rect, sx, sy, dx, dy, s);
            *width = (*width * s).max(0.5);
            let scaled: Vec<Stroke> = strokes
                .iter()
                .map(|st| match *st {
                    Stroke::Line(x0, y0, x1, y1) => Stroke::Line(
                        dx + (x0 - sx) * s,
                        dy + (y0 - sy) * s,
                        dx + (x1 - sx) * s,
                        dy + (y1 - sy) * s,
                    ),
                    Stroke::Circle(cx, cy, r) => {
                        Stroke::Circle(dx + (cx - sx) * s, dy + (cy - sy) * s, r * s)
                    }
                    Stroke::Arc(cx, cy, r, a0, a1) => {
                        Stroke::Arc(dx + (cx - sx) * s, dy + (cy - sy) * s, r * s, a0, a1)
                    }
                })
                .collect();
            *strokes = Arc::from(scaled);
        }
        Item::Polygon { rect, points, .. } => {
            scale_rect_uniform(rect, sx, sy, dx, dy, s);
            let scaled: Vec<(f32, f32)> = points
                .iter()
                .map(|&(px, py)| (dx + (px - sx) * s, dy + (py - sy) * s))
                .collect();
            *points = Arc::from(scaled);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::{HashMap, HashSet};
    use std::path::PathBuf;
    use winc_render::Renderer;
    use winc_typeset::{Colors as TypesetColors, Memo};

    fn layout_markdown(md: &str, col_w: f32) -> (Vec<winc_typeset::LaidBlock>, f32) {
        let mut renderer = Renderer::offscreen(
            col_w + 200.0,
            2000.0,
            1.0,
            Color::hex(0x0D1117),
            None,
            None,
        )
        .expect("offscreen renderer");
        let parsed = winc_preview::markdown::parse(md);
        let colors = TypesetColors::new(
            Color::hex(0xE6EDF3),
            Color::hex(0x8B949E),
            Color::hex(0x47B8DB),
            true,
        );
        let token_fn = |_kind| Color::hex(0xE6EDF3);
        let image_path_fn = |_raw: &str| -> Option<PathBuf> { None };
        let images: HashMap<PathBuf, ImageSlot> = HashMap::new();
        let toggled: HashSet<u64> = HashSet::new();
        let mut memo = Memo::default();
        let mut laid_blocks = Vec::new();
        let mut total_h = 0.0f32;

        let _ = renderer.draw(|frame| {
            for block in &parsed.blocks {
                let mut cx = Cx {
                    frame,
                    base: 16.0,
                    token: &token_fn,
                    surface: Color::hex(0x0D1117),
                    accent: Color::hex(0x47B8DB),
                    colors,
                    dark: true,
                    images: &images,
                    image_path: &image_path_fn,
                    wanted: Vec::new(),
                    memo: &mut memo,
                    toggled: &toggled,
                    text: String::new(),
                    chars: 0,
                    raw: None,
                    cell: None,
                    preedit: false,
                    line_numbers: true,
                    tall: f32::INFINITY,
                    repeat: 0,
                    toggles: HashMap::new(),
                    bleed: (0.0, 0.0),
                };
                let env = Env {
                    color: Color::hex(0xE6EDF3),
                    depth: 0,
                };
                let mut out = Out::default();
                let h = layout_block_strict(&mut cx, block, 0.0, 0.0, col_w, env, &mut out);
                let chars = cx.chars;
                let mut laid = winc_typeset::LaidBlock::new(
                    h,
                    out.items,
                    out.anchors,
                    cx.text.into_boxed_str(),
                    chars,
                    Vec::new().into_boxed_slice(),
                );
                laid.scrolls = out.scrolls;
                total_h += h;
                laid_blocks.push(laid);
            }
        });
        (laid_blocks, total_h)
    }

    fn assert_strictly_bounded(blocks: &[winc_typeset::LaidBlock], col_w: f32, allow_scroll: bool) {
        for (bi, block) in blocks.iter().enumerate() {
            if !allow_scroll {
                assert!(
                    block.scrolls.is_empty(),
                    "block {bi} unexpectedly emitted horizontal scroller: {:?}",
                    block.scrolls
                );
            }
            for sc in &block.scrolls {
                assert!(
                    sc.rect.x >= -WIDTH_EPS && sc.rect.right() <= col_w + WIDTH_EPS,
                    "block {bi} scroller rect {:?} exceeds [0, {col_w}]",
                    sc.rect
                );
            }
            for (ii, item) in block.items.iter().enumerate() {
                if block.scroller_of(ii).is_some() {
                    continue;
                }
                let (l, r) = item.span_x();
                assert!(
                    l >= -WIDTH_EPS && r <= col_w + WIDTH_EPS,
                    "block {bi} item {ii} spans x=[{l:.2}, {r:.2}], exceeding [0, {col_w}]"
                );
            }
        }
    }

    #[test]
    fn health_dashboard_table_fits_strictly_within_column_without_bleed_or_scroll() {
        let md = "\
| Dimension | Status | Delta vs 00:40 report | Summary |
|---|:---:|---|---|
| 交互与功能 UX | 🟢 | = | rules/case/localization/subagent/git identity 全 PASS；L1 5/5 PASS（pipeline harness、i18n/AdeckKit；未跑 xcodebuild GhosttyTests）。`lifecycle_and_ui_contracts` 0 violation。新增 16 commits 含 Bot 统一 transcript、持续流式输出、⌘⇧[ / ⌘⇧] 修复、iOS 虚拟化列表。 |
| 类似应用（Orca / Multica / Paseo / Peers） | 🟢 | = | 00:40 报告后近 2h 无新稳定版；最新仍为 Orca `v1.4.323`（12-25）、Multica `v0.17.4`（12-25）、Paseo `v0.22.5-nightly.20261225.1`、Winc nightly（12-26）。 |
| 代码与工程卫生 | 🟡 | ↓ 轻微 | 工作区干净；无新增静态违规；多个 daemon/macOS 文件继续超过 1,500 行软上限且体量增长（`api.rs` 5784、`broker.rs` 4838、`agent_api.rs` 4509、`AppState.swift` 5920 等）。 |";

        for col_w in [760.0f32, 640.0, 420.0] {
            let (blocks, h) = layout_markdown(md, col_w);
            assert_eq!(blocks.len(), 1);
            assert!(h > 60.0);
            assert_strictly_bounded(&blocks, col_w, false);

            let table_cols = blocks[0].items.iter().find_map(|item| match item {
                Item::Table { cols, .. } => Some(cols.clone()),
                _ => None,
            }).expect("table item emitted");
            assert_eq!(table_cols.len(), 4);
            let sum: f32 = table_cols.iter().sum();
            assert!(
                sum + 1.0 <= col_w + WIDTH_EPS,
                "at col_w={col_w}, table sum={sum} exceeds budget"
            );
            // Summary column should be noticeably wider than Status column.
            assert!(
                table_cols[3] > table_cols[1] * 2.0,
                "expected Summary col ({}) >> Status col ({}) at col_w={col_w}",
                table_cols[3],
                table_cols[1]
            );
        }
    }

    #[test]
    fn table_with_unbreakable_long_url_and_nested_containers_stays_bounded() {
        let md = "\
| Key | Value |
|---|---|
| URL | https://example.com/very/long/unbreakable/path/segment/with_no_spaces_at_all_1234567890_abcdefghijklmnopqrstuvwxyz |

> | Col A | Col B | Col C |
> |---|---|---|
> | Short | Medium label text | Very long prose explanation inside a blockquote table that must wrap cleanly without overflowing |

- List item
  | A | B |
  |---|---|
  | 1 | Extremely long sentence inside a table nested in a markdown list item so it verifies inner width clamping |

<details open>
<summary>Details table</summary>

| Name | Description |
|---|---|
| Alpha | Another long descriptive paragraph inside a collapsible details block that must stay strictly inside column width |

</details>";

        let (blocks, _) = layout_markdown(md, 460.0);
        assert_strictly_bounded(&blocks, 460.0, false);
    }

    #[test]
    fn extreme_column_count_table_keeps_scroller_strictly_within_column_width() {
        let headers: Vec<String> = (1..=24).map(|i| format!("C{i}")).collect();
        let seps: Vec<&str> = (1..=24).map(|_| "---").collect();
        let vals: Vec<String> = (1..=24).map(|i| format!("v{i}")).collect();
        let md = format!(
            "| {} |\n| {} |\n| {} |",
            headers.join(" | "),
            seps.join(" | "),
            vals.join(" | ")
        );
        let (blocks, _) = layout_markdown(&md, 360.0);
        assert_strictly_bounded(&blocks, 360.0, true);
        assert_eq!(blocks[0].scrolls.len(), 1);
        assert_eq!(blocks[0].scrolls[0].rect.x, 0.0);
        assert!((blocks[0].scrolls[0].rect.w - 360.0).abs() <= WIDTH_EPS);
    }

    #[test]
    fn wide_mermaid_diagram_display_math_and_inline_math_stay_strictly_bounded() {
        let mermaid = "\
```mermaid
sequenceDiagram
    participant AlphaServiceLongName as Alpha Service Long Name
    participant BetaGatewayComponent as Beta Gateway Component
    participant GammaWorkerCluster as Gamma Worker Cluster
    participant DeltaStorageEngine as Delta Storage Engine
    participant EpsilonMetricsNode as Epsilon Metrics Node
    AlphaServiceLongName->>BetaGatewayComponent: Send very long authenticated request payload with metadata
    BetaGatewayComponent->>GammaWorkerCluster: Dispatch asynchronous distributed processing job
    GammaWorkerCluster->>DeltaStorageEngine: Commit transactional snapshot record
    DeltaStorageEngine->>EpsilonMetricsNode: Emit telemetry latency histogram update
```";
        let (diag_blocks, _) = layout_markdown(mermaid, 360.0);
        assert_strictly_bounded(&diag_blocks, 360.0, false);

        let display_math = "$$\\sum_{i=1}^{n} \\frac{\\alpha_i \\beta_i \\gamma_i \\delta_i}{\\sqrt{x_i^2 + y_i^2 + z_i^2}} + \\int_{0}^{\\infty} e^{-t^2} \\cos(2\\pi k t)\\,dt = \\prod_{j=1}^{m} \\left(1 + \\frac{a_j + b_j + c_j}{d_j + e_j + f_j}\\right)$$";
        let (math_blocks, _) = layout_markdown(display_math, 280.0);
        assert_strictly_bounded(&math_blocks, 280.0, false);

        let inline_math = "Prefix $\\frac{a_1 + a_2 + a_3 + a_4 + a_5 + a_6 + a_7 + a_8 + a_9 + a_{10}}{b_1 + b_2 + b_3 + b_4 + b_5 + b_6 + b_7 + b_8 + b_9 + b_{10}}$ suffix";
        let (inline_blocks, _) = layout_markdown(inline_math, 220.0);
        assert_strictly_bounded(&inline_blocks, 220.0, false);
    }
}
