//! App-agnostic click-to-move cursor resolution for primary-screen terminals
//! and TUI input boxes when OSC 133 semantic prompt tracking is unavailable.
//!
//! Handles:
//! - Same-row cursor clicks (including wide/CJK `spacer_tail` normalization,
//!   prompt-gutter clamping, and trailing space-padding trimming).
//! - Terminal auto-wrapped multi-row lines (`row.wrap == true`).
//! - TUI multi-line input blocks (such as `agy`, Claude Code, Codex, Gemini
//!   CLI, OpenCode, and TraeCli) where wrapped or hard-newline rows are
//!   positioned explicitly by the application without setting `row.wrap`.
//!
//! Always resolves to pure horizontal arrow-key counts (`left` or `right`,
//! never vertical arrows) and conservatively returns `.zero` when the click
//! lands outside the cursor's editable input region (e.g. command output above
//! a divider rule, a divider rule itself, or a status footer below the input).

const std = @import("std");
const pagepkg = @import("page.zig");
const PageList = @import("PageList.zig");
const Screen = @import("Screen.zig");

const Cell = pagepkg.Cell;
const Pin = PageList.Pin;

/// Maximum vertical span (in visual rows) allowed between the cursor row and
/// the clicked row. Keeps synthetic arrow emission bounded and prevents jumps
/// across large amounts of unrelated output.
pub const max_row_span: usize = 24;

/// Maximum number of rows scanned above/below the cursor..click span to locate
/// enclosing horizontal divider rules, box borders, and the prompt-start row.
const context_scan_rows: usize = 48;

/// Maximum total rows tracked in the stack-allocated block window.
const max_block_rows: usize = max_row_span + 1 + context_scan_rows * 2;

/// Resulting horizontal arrow-key count to move the caret from `cursor` to
/// `click`. At most one of `left` or `right` is non-zero.
pub const Move = struct {
    left: usize = 0,
    right: usize = 0,

    pub const zero: Move = .{};

    pub inline fn isZero(self: Move) bool {
        return self.left == 0 and self.right == 0;
    }
};

const HorizontalRule = struct {
    left: usize,
    right: usize,
};

const PromptPrefix = struct {
    /// Column where the prompt leader glyph (e.g. `>`, `❯`, `›`) begins.
    leader_x: usize,
    /// First editable column after the prompt leader and trailing space.
    content_left: usize,
};

const VerticalBorders = struct {
    left_col: ?usize = null,
    right_col: ?usize = null,
    inner_left: usize,
    inner_right: usize,
};

const RowMetrics = struct {
    content_left: usize,
    row_end: usize,
    char_count: usize,
    terminal_wrap: bool,
    first_non_space_x: usize,
    first_glyph_width: usize,
    first_is_wide_or_cjk: bool,
    last_is_wide_or_cjk: bool,
    last_cp: u21,
    has_internal_space: bool,
    first_token_cols: usize,
    last_token_cols: usize,
};

/// Resolve the horizontal arrow-key movement needed to move the active cursor
/// on `screen` to `click_pin` without OSC 133 prompt metadata.
pub fn resolve(screen: *const Screen, click_pin: Pin) Move {
    const cursor_pin = screen.cursor.page_pin.*;

    // Fast path: click is on the same visual row as the hardware cursor.
    if (cursor_pin.node == click_pin.node and cursor_pin.y == click_pin.y) {
        return resolveSameRow(screen, cursor_pin, click_pin);
    }

    // Locate the bounded row span between cursor and click in O(max_row_span).
    var span_pins: [max_row_span + 1]Pin = undefined;
    const span = collectSpan(cursor_pin, click_pin, &span_pins) orelse return .zero;
    const rows = span_pins[0..span.len];

    // Mode 1: Pure terminal auto-wrap chain (`row.wrap == true` on every
    // boundary between the upper and lower pin).
    if (isTerminalWrapChain(rows)) {
        return resolveTerminalWrapChain(
            screen,
            rows,
            span.cursor_idx,
            span.click_idx,
            cursor_pin,
            click_pin,
        );
    }

    // Mode 2: TUI multi-line input block (software-wrapped or hard-newline
    // rows painted with explicit cursor positioning).
    return resolveTuiBlock(
        screen,
        rows,
        span.cursor_idx,
        span.click_idx,
        cursor_pin,
        click_pin,
    );
}

const SpanInfo = struct {
    len: usize,
    cursor_idx: usize,
    click_idx: usize,
};

/// Collect rows from top to bottom between `cursor_pin` and `click_pin` when
/// their vertical distance is within `max_row_span`. Avoids O(pages) scans.
fn collectSpan(
    cursor_pin: Pin,
    click_pin: Pin,
    out: *[max_row_span + 1]Pin,
) ?SpanInfo {
    // Try walking downward from cursor_pin (click is below cursor).
    {
        var cur = cursor_pin;
        cur.x = 0;
        out[0] = cur;
        var steps: usize = 0;
        while (steps < max_row_span) {
            const next = cur.down(1) orelse break;
            steps += 1;
            out[steps] = next;
            if (next.node == click_pin.node and next.y == click_pin.y) {
                return .{
                    .len = steps + 1,
                    .cursor_idx = 0,
                    .click_idx = steps,
                };
            }
            cur = next;
        }
    }

    // Try walking upward from cursor_pin (click is above cursor).
    {
        var rev: [max_row_span + 1]Pin = undefined;
        var cur = cursor_pin;
        cur.x = 0;
        rev[0] = cur;
        var steps: usize = 0;
        while (steps < max_row_span) {
            const prev = cur.up(1) orelse break;
            steps += 1;
            rev[steps] = prev;
            if (prev.node == click_pin.node and prev.y == click_pin.y) {
                const len = steps + 1;
                for (0..len) |i| {
                    out[i] = rev[len - 1 - i];
                }
                return .{
                    .len = len,
                    .cursor_idx = steps,
                    .click_idx = 0,
                };
            }
            cur = prev;
        }
    }

    return null;
}

fn isTerminalWrapChain(rows: []const Pin) bool {
    if (rows.len < 2) return false;
    for (rows[0 .. rows.len - 1]) |row_pin| {
        if (!row_pin.rowAndCell().row.wrap) return false;
    }
    return true;
}

fn resolveSameRow(
    screen: *const Screen,
    cursor_pin: Pin,
    click_pin: Pin,
) Move {
    const rac = cursor_pin.rowAndCell();
    const cells = cursor_pin.node.page().getCells(rac.row);
    if (cells.len == 0) return .zero;

    // Never emit arrows if the cursor itself somehow rests on a divider rule.
    if (detectHorizontalRule(cells) != null) return .zero;

    const cursor_x = normalizedCursorX(cells, cursor_pin.x, screen.cursor.pending_wrap);
    const click_x = normalizedClickX(cells, click_pin.x);
    if (click_x == cursor_x) return .zero;

    const borders = detectSingleRowBorders(cells, cursor_x);
    if (borders.left_col) |lcol| {
        if (click_x <= lcol) return .zero;
    }
    if (borders.right_col) |rcol| {
        if (click_x >= rcol) return .zero;
    }

    // Clamp clicks on a TUI prompt or continuation gutter (`> `, `❯ `, `  `,
    // etc.) to the first editable column so clicking left-gutter chrome lands
    // cleanly at the start of the row's input instead of overshooting.
    const content_left = inferSameRowContentLeft(cursor_pin, cells, borders, cursor_x);

    const row_end = computeRowEnd(
        cells,
        content_left,
        borders.inner_right,
        rac.row.wrap,
        cursor_x,
    );

    const eff_cursor = std.math.clamp(cursor_x, content_left, row_end);
    const eff_click = std.math.clamp(click_x, content_left, row_end);
    if (eff_click == eff_cursor) return .zero;

    const lo = @min(eff_cursor, eff_click);
    const hi = @max(eff_cursor, eff_click);
    const moves = countCaretStops(cells, lo, hi, rac.row.wrap);
    if (moves == 0) return .zero;

    return if (eff_click > eff_cursor)
        .{ .right = moves }
    else
        .{ .left = moves };
}

fn inferSameRowContentLeft(
    cursor_pin: Pin,
    cells: []const Cell,
    borders: VerticalBorders,
    cursor_x: usize,
) usize {
    var content_left: usize = borders.inner_left;
    if (borders.left_col != null and
        content_left < borders.inner_right and
        isBlankCell(cells[content_left]) and
        cursor_x >= content_left + 1)
    {
        content_left += 1;
    }

    const own_prefix = detectPromptPrefix(cells, borders.inner_left, borders.inner_right);
    if (own_prefix) |prefix| {
        if (prefix.leader_x == borders.inner_left) {
            return if (cursor_x >= prefix.content_left) prefix.content_left else content_left;
        }
    }

    // Check upward for an enclosing prompt-start row whose continuation gutter
    // covers the current row (e.g. clicking the `  ` left gutter of row 2 in
    // agy, or clicking `>` inside an indented `  > quote` continuation row).
    if (cursor_x > borders.inner_left and
        borders.inner_left < borders.inner_right and
        isBlankCell(cells[borders.inner_left]))
    {
        var min_indent: usize = firstNonSpaceInRange(
            cells,
            borders.inner_left,
            borders.inner_right,
        ) orelse borders.inner_right;
        var cur = cursor_pin;
        cur.x = 0;
        var steps: usize = 0;
        while (steps < context_scan_rows) : (steps += 1) {
            const prev = cur.up(1) orelse break;
            const prev_cells = prev.node.page().getCells(prev.rowAndCell().row);
            if (detectHorizontalRule(prev_cells) != null) break;
            if (!matchesBorders(prev_cells, borders)) break;

            if (detectPromptPrefix(prev_cells, borders.inner_left, borders.inner_right)) |p| {
                const encloses_own = if (own_prefix) |op|
                    p.leader_x < op.leader_x and p.content_left <= op.leader_x
                else
                    true;
                if (encloses_own and
                    p.content_left <= min_indent and
                    p.content_left <= cursor_x)
                {
                    return p.content_left;
                }
                if (p.leader_x == borders.inner_left) break;
            }

            const prev_first = firstNonSpaceInRange(
                prev_cells,
                borders.inner_left,
                borders.inner_right,
            ) orelse borders.inner_right;
            min_indent = @min(min_indent, prev_first);
            if (min_indent <= borders.inner_left) break;
            cur = prev;
        }
    }

    if (own_prefix) |prefix| {
        if (cursor_x >= prefix.content_left) return prefix.content_left;
    }
    return content_left;
}

fn resolveTerminalWrapChain(
    screen: *const Screen,
    rows: []const Pin,
    cursor_idx: usize,
    click_idx: usize,
    cursor_pin: Pin,
    click_pin: Pin,
) Move {
    var metrics: [max_row_span + 1]RowMetrics = undefined;

    const top_rac = rows[0].rowAndCell();
    const top_cells = rows[0].node.page().getCells(top_rac.row);
    const cursor_row_cells = rows[cursor_idx].node.page().getCells(rows[cursor_idx].rowAndCell().row);
    const cursor_x = normalizedCursorX(cursor_row_cells, cursor_pin.x, screen.cursor.pending_wrap);
    const click_row_cells = rows[click_idx].node.page().getCells(rows[click_idx].rowAndCell().row);
    const click_x = normalizedClickX(click_row_cells, click_pin.x);

    // On the very first row of a wrapped line (not itself a continuation),
    // clamp clicks on a simple prompt prefix (`> `, `$ `, etc.) to the start
    // of input when the cursor is at or after it.
    var top_content_left: usize = 0;
    if (!top_rac.row.wrap_continuation) {
        if (detectPromptPrefix(top_cells, 0, top_cells.len)) |prefix| {
            if (cursor_idx > 0 or cursor_x >= prefix.content_left) {
                top_content_left = prefix.content_left;
            }
        }
    }

    for (rows, 0..) |row_pin, i| {
        const rac = row_pin.rowAndCell();
        const cells = row_pin.node.page().getCells(rac.row);
        const c_left: usize = if (i == 0) top_content_left else 0;
        const opt_cursor: ?usize = if (i == cursor_idx) cursor_x else null;
        metrics[i] = analyzeRow(cells, c_left, cells.len, rac.row.wrap, opt_cursor);
    }

    const cursor_off = rowCaretOffset(
        cursor_row_cells,
        metrics[cursor_idx],
        cursor_x,
    );
    const click_off = rowCaretOffset(
        click_row_cells,
        metrics[click_idx],
        click_x,
    );

    if (click_idx > cursor_idx) {
        var moves = metrics[cursor_idx].char_count - cursor_off;
        for (cursor_idx + 1..click_idx) |i| {
            moves += metrics[i].char_count;
        }
        moves += click_off;
        return if (moves > 0) .{ .right = moves } else .zero;
    } else {
        var moves = cursor_off;
        var i = cursor_idx;
        while (i > click_idx + 1) {
            i -= 1;
            moves += metrics[i].char_count;
        }
        moves += metrics[click_idx].char_count - click_off;
        return if (moves > 0) .{ .left = moves } else .zero;
    }
}

fn resolveTuiBlock(
    screen: *const Screen,
    span_rows: []const Pin,
    span_cursor_idx: usize,
    span_click_idx: usize,
    cursor_pin: Pin,
    click_pin: Pin,
) Move {
    // Never cross or land on a horizontal divider rule.
    for (span_rows) |row_pin| {
        const cells = row_pin.node.page().getCells(row_pin.rowAndCell().row);
        if (detectHorizontalRule(cells) != null) return .zero;
    }

    // Detect consistent vertical box borders (`│`, `┃`, `║`, `▎`, etc.) across
    // the cursor..click span.
    const borders = detectSpanBorders(span_rows);

    const cursor_cells = span_rows[span_cursor_idx].node.page().getCells(
        span_rows[span_cursor_idx].rowAndCell().row,
    );
    const click_cells = span_rows[span_click_idx].node.page().getCells(
        span_rows[span_click_idx].rowAndCell().row,
    );
    const cursor_x = normalizedCursorX(cursor_cells, cursor_pin.x, screen.cursor.pending_wrap);
    const click_x = normalizedClickX(click_cells, click_pin.x);

    if (borders.left_col) |lcol| {
        if (cursor_x <= lcol or click_x <= lcol) return .zero;
    }
    if (borders.right_col) |rcol| {
        if (cursor_x >= rcol or click_x >= rcol) return .zero;
    }

    // Expand upward and downward to discover enclosing horizontal rules and
    // any prompt-start row above the span.
    var above_rev: [context_scan_rows]Pin = undefined;
    var above_len: usize = 0;
    var top_rule: ?HorizontalRule = null;
    {
        var cur = span_rows[0];
        while (above_len < context_scan_rows) {
            const prev = cur.up(1) orelse break;
            const cells = prev.node.page().getCells(prev.rowAndCell().row);
            if (detectHorizontalRule(cells)) |rule| {
                top_rule = rule;
                break;
            }
            if (!matchesBorders(cells, borders)) break;
            above_rev[above_len] = prev;
            above_len += 1;
            cur = prev;
        }
    }

    var below: [context_scan_rows]Pin = undefined;
    var below_len: usize = 0;
    var bot_rule: ?HorizontalRule = null;
    {
        var cur = span_rows[span_rows.len - 1];
        while (below_len < context_scan_rows) {
            const next = cur.down(1) orelse break;
            const cells = next.node.page().getCells(next.rowAndCell().row);
            if (detectHorizontalRule(cells)) |rule| {
                bot_rule = rule;
                break;
            }
            if (!matchesBorders(cells, borders)) break;
            below[below_len] = next;
            below_len += 1;
            cur = next;
        }
    }

    // Assemble the contiguous block window top-to-bottom.
    var block_pins: [max_block_rows]Pin = undefined;
    var block_len: usize = 0;
    for (0..above_len) |i| {
        block_pins[block_len] = above_rev[above_len - 1 - i];
        block_len += 1;
    }
    const span_offset = block_len;
    for (span_rows) |p| {
        block_pins[block_len] = p;
        block_len += 1;
    }
    for (0..below_len) |i| {
        block_pins[block_len] = below[i];
        block_len += 1;
    }

    const cursor_idx = span_offset + span_cursor_idx;
    const click_idx = span_offset + span_click_idx;
    const span_hi = @max(cursor_idx, click_idx);
    const is_enclosed = (top_rule != null and bot_rule != null) or
        (borders.left_col != null and borders.right_col != null);

    // Locate the prompt-start row at or above `cursor_idx`.
    const prompt_match = findPromptRow(
        block_pins[0..block_len],
        cursor_idx,
        borders.inner_left,
        borders.inner_right,
    );

    // Determine layout mode and per-row `content_left`.
    const BlockLayout = enum {
        prompt_indented,
        enclosed_prompt_unindented,
        enclosed_plain,
    };

    var layout: BlockLayout = undefined;
    var prompt_idx: usize = 0;
    var prompt_content_left: usize = borders.inner_left;
    var cont_content_left: usize = borders.inner_left;
    var block_top_idx: usize = 0;
    var block_bot_idx: usize = block_len - 1;

    if (prompt_match) |pm| {
        // Click above the prompt-start row belongs to earlier history/output.
        if (click_idx < pm.row_idx) return .zero;

        // Refuse to cross a second prompt-start row below `pm.row_idx`
        // (e.g. two separate shell commands `$ cmd1` / `$ cmd2`).
        for (pm.row_idx + 1..span_hi + 1) |r| {
            const r_cells = block_pins[r].node.page().getCells(block_pins[r].rowAndCell().row);
            if (detectPromptPrefix(r_cells, borders.inner_left, borders.inner_right)) |other| {
                if (other.leader_x <= pm.prefix.leader_x) return .zero;
            }
        }

        // Check whether every continuation row in `pm.row_idx + 1 ..= span_hi`
        // preserves the prompt's continuation gutter indent (`  `).
        var all_indented = true;
        for (pm.row_idx + 1..span_hi + 1) |r| {
            const r_cells = block_pins[r].node.page().getCells(block_pins[r].rowAndCell().row);
            if (!isBlankRange(r_cells, borders.inner_left, pm.prefix.content_left)) {
                all_indented = false;
                break;
            }
        }

        prompt_idx = pm.row_idx;
        prompt_content_left = pm.prefix.content_left;
        block_top_idx = pm.row_idx;

        if (all_indented) {
            layout = .prompt_indented;
            cont_content_left = pm.prefix.content_left;

            // Extend block bottom through contiguous valid indented
            // continuation rows below `span_hi`.
            block_bot_idx = span_hi;
            var r = span_hi + 1;
            while (r < block_len) : (r += 1) {
                const r_cells = block_pins[r].node.page().getCells(block_pins[r].rowAndCell().row);
                if (detectPromptPrefix(r_cells, borders.inner_left, borders.inner_right)) |other| {
                    if (other.leader_x <= pm.prefix.leader_x) break;
                }
                if (!isBlankRange(r_cells, borders.inner_left, cont_content_left)) break;
                block_bot_idx = r;
            }
        } else if (is_enclosed) {
            layout = .enclosed_prompt_unindented;
            cont_content_left = inferUnindentedBoxLeft(
                block_pins[pm.row_idx + 1 .. block_len],
                borders,
                cursor_x,
                cursor_idx > pm.row_idx,
            );
        } else {
            // Unenclosed and non-indented continuation (e.g. clicking into a
            // status footer like `esc to cancel` when no rule separates it).
            return .zero;
        }
    } else if (is_enclosed) {
        layout = .enclosed_plain;
        cont_content_left = inferEnclosedPlainLeft(
            block_pins[0..block_len],
            borders,
            cursor_x,
        );
        prompt_content_left = cont_content_left;
    } else {
        // Neither a recognized prompt block nor an enclosed input box.
        return .zero;
    }

    // Determine the nominal right boundary of the input box.
    var box_inner_right: usize = borders.inner_right;
    if (borders.right_col == null) {
        if (top_rule != null and bot_rule != null) {
            const rule_right = @max(top_rule.?.right, bot_rule.?.right);
            if (rule_right > borders.inner_left) {
                box_inner_right = @min(borders.inner_right, rule_right);
            }
        } else if (top_rule) |tr| {
            if (tr.right > borders.inner_left) {
                box_inner_right = @min(borders.inner_right, tr.right);
            }
        } else if (bot_rule) |br| {
            if (br.right > borders.inner_left) {
                box_inner_right = @min(borders.inner_right, br.right);
            }
        }
    }

    // Analyze all rows inside `[block_top_idx ..= block_bot_idx]` so we know
    // both the true maximum content right edge of the input box and whether
    // non-empty continuation rows exist below `click_idx`.
    var block_max_row_end: usize = 0;
    var has_non_empty_below_click = false;
    var span_metrics: [max_row_span + 1]RowMetrics = undefined;

    for (block_top_idx..block_bot_idx + 1) |r| {
        const rac = block_pins[r].rowAndCell();
        const cells = block_pins[r].node.page().getCells(rac.row);
        const c_left: usize = switch (layout) {
            .prompt_indented => cont_content_left,
            .enclosed_prompt_unindented => if (r == prompt_idx) prompt_content_left else cont_content_left,
            .enclosed_plain => cont_content_left,
        };
        const r_right = @min(box_inner_right, cells.len);
        const opt_cursor: ?usize = if (r == cursor_idx) cursor_x else null;
        const m = analyzeRow(cells, c_left, r_right, rac.row.wrap, opt_cursor);

        if (m.char_count > 0 and m.row_end > block_max_row_end) {
            block_max_row_end = m.row_end;
        }
        if (r > click_idx and m.char_count > 0) {
            has_non_empty_below_click = true;
        }
        if (r >= span_offset and r < span_offset + span_rows.len) {
            span_metrics[r - span_offset] = m;
        }
    }

    // Guard against clicking empty terminal space below an unbordered prompt
    // (when no bottom rule/border encloses it and no input follows below).
    if (click_idx > cursor_idx and span_metrics[span_click_idx].char_count == 0) {
        const bounded_below = bot_rule != null or
            (borders.left_col != null and borders.right_col != null) or
            has_non_empty_below_click;
        if (!bounded_below) return .zero;
    }

    // Estimate the TUI's effective wrap right edge. TUIs commonly reserve
    // 0..2 right-edge cells for padding/EOL-cursor (plus up to 1 leftover cell
    // before a 2-cell CJK glyph), so if any row in the block reaches within
    // `soft_margin` of `box_inner_right`, `block_max_row_end` reflects the
    // actual wrap margin.
    const soft_margin: usize = @min(@as(usize, 3), box_inner_right / 4);
    const effective_right: usize = if (block_max_row_end > 0 and
        block_max_row_end + soft_margin >= box_inner_right)
        block_max_row_end
    else
        box_inner_right;

    const cursor_off = rowCaretOffset(
        cursor_cells,
        span_metrics[span_cursor_idx],
        cursor_x,
    );
    const click_off = rowCaretOffset(
        click_cells,
        span_metrics[span_click_idx],
        click_x,
    );

    if (span_click_idx > span_cursor_idx) {
        // Moving DOWN / RIGHT from row 0 to row `span_rows.len - 1`.
        var moves = span_metrics[span_cursor_idx].char_count - cursor_off;
        for (span_cursor_idx..span_click_idx) |i| {
            const upper = span_metrics[i];
            const lower = span_metrics[i + 1];
            const usable_w = if (effective_right > upper.content_left)
                effective_right - upper.content_left
            else
                1;
            moves += boundaryStep(upper, lower, effective_right, usable_w);
            if (i + 1 < span_click_idx) {
                moves += lower.char_count;
            }
        }
        moves += click_off;
        return if (moves > 0) .{ .right = moves } else .zero;
    } else {
        // Moving UP / LEFT from row `span_rows.len - 1` to row 0.
        var moves = cursor_off;
        var i = span_cursor_idx;
        while (i > span_click_idx) {
            i -= 1;
            const upper = span_metrics[i];
            const lower = span_metrics[i + 1];
            const usable_w = if (effective_right > upper.content_left)
                effective_right - upper.content_left
            else
                1;
            moves += boundaryStep(upper, lower, effective_right, usable_w);
            if (i > span_click_idx) {
                moves += upper.char_count;
            }
        }
        moves += span_metrics[span_click_idx].char_count - click_off;
        return if (moves > 0) .{ .left = moves } else .zero;
    }
}

/// Determine the buffer-index step between the end of `upper` and the start of
/// `lower`:
/// - `0` for character/CJK soft wraps and mid-token wraps (no hidden separator).
/// - `1` for explicit hard newlines (`\n`) and English word-wraps that elided
///   a breaking space.
fn boundaryStep(
    upper: RowMetrics,
    lower: RowMetrics,
    effective_right: usize,
    usable_width: usize,
) usize {
    if (upper.terminal_wrap) return 0;
    if (upper.char_count == 0 or lower.char_count == 0) return 1;

    const first_w = lower.first_glyph_width;

    // Leading spaces after the gutter on the lower row indicate an intentional
    // indented new line unless the upper row filled to the wrap margin.
    if (lower.first_non_space_x > lower.content_left and upper.row_end < effective_right) {
        return 1;
    }

    // If the first glyph of `lower` could have fit on `upper`, the break was
    // either an explicit hard newline or an English word-wrap with an elided
    // space — both occupy 1 character position in the input buffer.
    if (upper.row_end + first_w <= effective_right) return 1;

    // `upper` reached the effective wrap margin. CJK / wide glyphs and
    // explicit hyphen/slash breaks wrap without eliding a space.
    if (upper.last_is_wide_or_cjk or lower.first_is_wide_or_cjk) return 0;
    if (upper.last_cp == '-' or upper.last_cp == '/') return 0;

    // If a narrow word preceded by a space on `upper` happened to end on the
    // exact last column before another narrow word on `lower`, a word-wrapping
    // TUI would have wrapped their concatenation as a single word unless there
    // was an elided space (or hard newline) between them.
    if (upper.has_internal_space and
        upper.last_token_cols + lower.first_token_cols <= usable_width)
    {
        return 1;
    }

    return 0;
}

const PromptMatch = struct {
    row_idx: usize,
    prefix: PromptPrefix,
};

fn findPromptRow(
    block_pins: []const Pin,
    cursor_idx: usize,
    inner_left: usize,
    inner_right: usize,
) ?PromptMatch {
    var best: ?PromptMatch = null;
    var i: usize = cursor_idx + 1;
    while (i > 0) {
        i -= 1;
        const cells = block_pins[i].node.page().getCells(block_pins[i].rowAndCell().row);
        if (detectPromptPrefix(cells, inner_left, inner_right)) |p| {
            if (best == null) {
                best = .{ .row_idx = i, .prefix = p };
                if (p.leader_x == inner_left) break;
            } else {
                const cur = best.?;
                if (p.leader_x < cur.prefix.leader_x and p.content_left <= cur.prefix.leader_x) {
                    // Outer prompt encloses an indented `  > quote` continuation.
                    best = .{ .row_idx = i, .prefix = p };
                    if (p.leader_x == inner_left) break;
                } else {
                    // Hit an earlier sibling prompt at the same/deeper column.
                    break;
                }
            }
        } else if (best) |cur| {
            // Only keep scanning above an indented candidate prompt while
            // intervening rows stay indented at or past `cur.prefix.leader_x`.
            if (!isBlankRange(cells, inner_left, cur.prefix.leader_x)) break;
        }
    }
    return best;
}

fn inferUnindentedBoxLeft(
    cont_pins: []const Pin,
    borders: VerticalBorders,
    cursor_x: usize,
    cursor_in_cont: bool,
) usize {
    var left = borders.inner_left;
    if (borders.left_col != null) {
        var all_padded = true;
        var saw_non_empty = false;
        for (cont_pins) |p| {
            const cells = p.node.page().getCells(p.rowAndCell().row);
            if (firstNonSpaceInRange(cells, borders.inner_left, borders.inner_right)) |fx| {
                saw_non_empty = true;
                if (fx <= borders.inner_left) {
                    all_padded = false;
                    break;
                }
            }
        }
        if (saw_non_empty and all_padded) {
            left = borders.inner_left + 1;
        }
    }
    if (cursor_in_cont) left = @min(left, cursor_x);
    return left;
}

fn inferEnclosedPlainLeft(
    pins: []const Pin,
    borders: VerticalBorders,
    cursor_x: usize,
) usize {
    var min_indent: ?usize = null;
    for (pins) |p| {
        const cells = p.node.page().getCells(p.rowAndCell().row);
        if (firstNonSpaceInRange(cells, borders.inner_left, borders.inner_right)) |fx| {
            const indent = fx - borders.inner_left;
            min_indent = if (min_indent) |cur| @min(cur, indent) else indent;
        }
    }
    const indent = min_indent orelse 0;
    const gutter: usize = if (borders.left_col != null)
        // Bordered box: 1-cell padding (`│ text`), or 3-cell scrolled prompt
        // gutter (`│   text`).
        if (indent == 3) 3 else if (indent >= 1) 1 else 0
    else
        // Unbordered ruled box: 2-cell scrolled continuation gutter (`  text`).
        if (indent == 2) 2 else 0;

    return @min(borders.inner_left + gutter, cursor_x);
}

fn analyzeRow(
    cells: []const Cell,
    content_left: usize,
    inner_right: usize,
    terminal_wrap: bool,
    cursor_x: ?usize,
) RowMetrics {
    const right = @min(inner_right, cells.len);
    const left = @min(content_left, right);
    const row_end = computeRowEnd(cells, left, right, terminal_wrap, cursor_x);
    const char_count = countCaretStops(cells, left, row_end, terminal_wrap);

    var first_non_space_x: usize = row_end;
    var first_glyph_width: usize = 1;
    var first_is_wide_or_cjk = false;
    var last_is_wide_or_cjk = false;
    var last_cp: u21 = 0;
    var has_internal_space = false;
    var first_token_cols: usize = 0;
    var in_first_token = false;
    var finished_first_token = false;
    var last_token_cols: usize = 0;
    var saw_non_space = false;

    var x = left;
    while (x < row_end) : (x += 1) {
        const cell = cells[x];
        if (cell.wide == .spacer_tail or cell.wide == .spacer_head) continue;

        const w: usize = cell.gridWidth();
        const cp = cell.codepoint();
        const is_space = !cell.hasText() or cp == ' ';

        if (is_space) {
            if (saw_non_space) {
                has_internal_space = true;
                if (in_first_token) {
                    in_first_token = false;
                    finished_first_token = true;
                }
                last_token_cols = 0;
            }
            continue;
        }

        const wide_or_cjk = cell.wide == .wide or isCjkCodepoint(cp);
        if (!saw_non_space) {
            saw_non_space = true;
            first_non_space_x = x;
            first_glyph_width = w;
            first_is_wide_or_cjk = wide_or_cjk;
            in_first_token = true;
        }
        if (in_first_token and !finished_first_token) {
            first_token_cols += w;
        }
        last_token_cols += w;
        last_is_wide_or_cjk = wide_or_cjk;
        last_cp = cp;
    }

    return .{
        .content_left = left,
        .row_end = row_end,
        .char_count = char_count,
        .terminal_wrap = terminal_wrap,
        .first_non_space_x = first_non_space_x,
        .first_glyph_width = first_glyph_width,
        .first_is_wide_or_cjk = first_is_wide_or_cjk,
        .last_is_wide_or_cjk = last_is_wide_or_cjk,
        .last_cp = last_cp,
        .has_internal_space = has_internal_space,
        .first_token_cols = first_token_cols,
        .last_token_cols = last_token_cols,
    };
}

fn rowCaretOffset(
    cells: []const Cell,
    m: RowMetrics,
    raw_x: usize,
) usize {
    const clamped = std.math.clamp(raw_x, m.content_left, m.row_end);
    return countCaretStops(cells, m.content_left, clamped, m.terminal_wrap);
}

fn normalizedClickX(cells: []const Cell, x: usize) usize {
    if (x < cells.len and cells[x].wide == .spacer_tail and x > 0) {
        return x - 1;
    }
    return @min(x, cells.len);
}

fn normalizedCursorX(cells: []const Cell, x: usize, pending_wrap: bool) usize {
    if (pending_wrap and cells.len > 0 and x + 1 == cells.len) {
        return cells.len;
    }
    return normalizedClickX(cells, x);
}

/// Compute the exclusive right column of editable content on a row:
/// - For terminal-wrapped rows (`terminal_wrap == true`), trailing spaces are
///   real characters that flowed across the right margin, so we keep up to the
///   last written cell (excluding trailing unwritten `0x00` cells).
/// - For non-wrapped rows, trailing space padding is trimmed so clicking empty
///   space past the end of input does not flood stray arrow keys, while
///   preserving spaces explicitly typed before `cursor_x` and ignoring
///   right-aligned hints separated by 4+ unwritten cells.
fn computeRowEnd(
    cells: []const Cell,
    content_left: usize,
    inner_right: usize,
    terminal_wrap: bool,
    cursor_x: ?usize,
) usize {
    const right = @min(inner_right, cells.len);
    const left = @min(content_left, right);

    if (terminal_wrap) {
        var end = right;
        while (end > left) {
            const c = cells[end - 1];
            if (c.wide == .spacer_head) {
                end -= 1;
                continue;
            }
            if (!c.hasText() and c.wide != .spacer_tail) {
                end -= 1;
                continue;
            }
            break;
        }
        if (cursor_x) |cx| {
            end = @max(end, @min(cx, right));
        }
        return end;
    }

    var last_non_space_end: usize = left;
    var unwritten_run: usize = 0;
    var x = left;
    while (x < right) : (x += 1) {
        const c = cells[x];
        if (c.wide == .spacer_tail or c.wide == .spacer_head) continue;

        if (!c.hasText()) {
            unwritten_run += 1;
            // Four or more consecutive unwritten cells after text indicate a
            // cursor-positioned layout gap (e.g. RPROMPT or right-aligned
            // status badge) rather than user-typed spaces.
            if (last_non_space_end > left and unwritten_run >= 4) {
                break;
            }
            continue;
        }

        unwritten_run = 0;
        if (c.codepoint() != ' ') {
            last_non_space_end = @min(x + c.gridWidth(), right);
        }
    }

    var end = last_non_space_end;
    if (cursor_x) |cx_raw| {
        const cx = @min(cx_raw, right);
        if (cx > end) {
            // Preserve spaces the user typed immediately before the cursor,
            // while avoiding counting large unwritten gaps if an app parked
            // the cursor far to the right on an empty row.
            const gap = cx - end;
            var all_written = true;
            for (cells[end..cx]) |c| {
                if (c.wide == .spacer_tail or c.wide == .spacer_head) continue;
                if (!c.hasText()) {
                    all_written = false;
                    break;
                }
            }
            if (all_written or gap < 4) {
                end = cx;
            }
        }
    }

    return end;
}

/// Count character caret stops in `cells[lo..hi]`. Skips wide-char spacers and
/// skips large runs of unwritten cells while preserving normal glyphs, spaces,
/// and short CUF-skipped spaces inside `[content_left ..< row_end]`.
fn countCaretStops(
    cells: []const Cell,
    lo: usize,
    hi: usize,
    terminal_wrap: bool,
) usize {
    const start = @min(lo, cells.len);
    const end = @min(hi, cells.len);
    if (start >= end) return 0;

    var moves: usize = 0;
    var unwritten_run: usize = 0;
    for (cells[start..end]) |cell| {
        if (cell.wide == .spacer_tail or cell.wide == .spacer_head) continue;
        if (cell.hasText()) {
            if (unwritten_run > 0 and unwritten_run < 4) {
                moves += unwritten_run;
            }
            unwritten_run = 0;
            moves += 1;
        } else if (!terminal_wrap) {
            unwritten_run += 1;
        }
    }
    if (!terminal_wrap and unwritten_run > 0 and unwritten_run < 4) {
        moves += unwritten_run;
    }
    return moves;
}

fn detectSingleRowBorders(cells: []const Cell, cursor_x: usize) VerticalBorders {
    var result: VerticalBorders = .{
        .inner_left = 0,
        .inner_right = cells.len,
    };
    if (cells.len < 4) return result;

    if (findLeftBorderCol(cells)) |lcol| {
        if (cursor_x > lcol) {
            result.left_col = lcol;
            result.inner_left = lcol + 1;
        }
    }
    if (findRightBorderCol(cells)) |rcol| {
        if (cursor_x < rcol and rcol > result.inner_left) {
            result.right_col = rcol;
            result.inner_right = rcol;
        }
    }
    return result;
}

fn detectSpanBorders(rows: []const Pin) VerticalBorders {
    const first_cells = rows[0].node.page().getCells(rows[0].rowAndCell().row);
    var result: VerticalBorders = .{
        .inner_left = 0,
        .inner_right = first_cells.len,
    };
    if (first_cells.len < 4) return result;

    if (findLeftBorderCol(first_cells)) |lcol| {
        var all_match = true;
        for (rows[1..]) |p| {
            const cells = p.node.page().getCells(p.rowAndCell().row);
            if (lcol >= cells.len or !isVerticalBorderChar(cells[lcol].codepoint()) or
                !isBlankRange(cells, 0, lcol))
            {
                all_match = false;
                break;
            }
        }
        if (all_match) {
            result.left_col = lcol;
            result.inner_left = lcol + 1;
        }
    }

    if (findRightBorderCol(first_cells)) |rcol| {
        var all_match = true;
        for (rows[1..]) |p| {
            const cells = p.node.page().getCells(p.rowAndCell().row);
            if (rcol >= cells.len or !isVerticalBorderChar(cells[rcol].codepoint()) or
                !isBlankRange(cells, rcol + 1, cells.len))
            {
                all_match = false;
                break;
            }
        }
        if (all_match and rcol > result.inner_left) {
            result.right_col = rcol;
            result.inner_right = rcol;
        }
    }

    return result;
}

fn matchesBorders(cells: []const Cell, borders: VerticalBorders) bool {
    if (borders.left_col) |lcol| {
        if (lcol >= cells.len or !isVerticalBorderChar(cells[lcol].codepoint())) return false;
    }
    if (borders.right_col) |rcol| {
        if (rcol >= cells.len or !isVerticalBorderChar(cells[rcol].codepoint())) return false;
    }
    return true;
}

fn findLeftBorderCol(cells: []const Cell) ?usize {
    const limit = @min(@as(usize, 3), cells.len);
    for (0..limit) |x| {
        const c = cells[x];
        if (isBlankCell(c)) continue;
        if (isVerticalBorderChar(c.codepoint())) return x;
        return null;
    }
    return null;
}

fn findRightBorderCol(cells: []const Cell) ?usize {
    if (cells.len < 4) return null;
    const min_x = cells.len / 2;
    var x = cells.len;
    while (x > min_x) {
        x -= 1;
        const c = cells[x];
        if (c.wide == .spacer_tail or c.wide == .spacer_head) continue;
        if (isBlankCell(c)) continue;
        if (isVerticalBorderChar(c.codepoint())) return x;
        return null;
    }
    return null;
}

/// Detect whether `cells` is a horizontal divider or box top/bottom rule
/// (e.g. `────────`, `──────── ctx 78% ──`, `╭────╮`, `╰────╯`).
fn detectHorizontalRule(cells: []const Cell) ?HorizontalRule {
    if (cells.len < 6) return null;

    var first_non_space: ?usize = null;
    var last_non_space: ?usize = null;
    var first_is_rule = false;
    var last_is_rule = false;
    var rule_chars: usize = 0;
    var cur_run: usize = 0;
    var max_run: usize = 0;

    for (cells, 0..) |c, x| {
        if (c.wide == .spacer_tail or c.wide == .spacer_head) continue;
        if (isBlankCell(c)) {
            cur_run = 0;
            continue;
        }
        const cp = c.codepoint();
        const is_rule = isHorizontalRuleChar(cp);
        const is_edge = is_rule or isHorizontalBorderCorner(cp);

        if (first_non_space == null) {
            first_non_space = x;
            first_is_rule = is_edge;
        }
        last_non_space = x + c.gridWidth();
        last_is_rule = is_edge;

        if (is_rule) {
            rule_chars += 1;
            cur_run += 1;
            if (cur_run > max_run) max_run = cur_run;
        } else {
            cur_run = 0;
        }
    }

    const first = first_non_space orelse return null;
    const last = last_non_space orelse return null;
    if (!first_is_rule) return null;

    const span_width = last - first;
    if (span_width * 2 < cells.len and span_width < 12) return null;

    const valid_with_right_edge = last_is_rule and max_run >= 4 and rule_chars >= 6;
    const valid_with_right_label = max_run >= 8 and rule_chars >= 8;
    if (!valid_with_right_edge and !valid_with_right_label) return null;

    return .{ .left = first, .right = last };
}

/// Detect a recognized TUI or shell prompt prefix inside `cells[inner_left..inner_right]`
/// (such as `> `, `>>> `, `❯ `, `› `, `» `, `➜ `, `$ `, `% `).
fn detectPromptPrefix(
    cells: []const Cell,
    inner_left: usize,
    inner_right: usize,
) ?PromptPrefix {
    const right = @min(inner_right, cells.len);
    const left = @min(inner_left, right);
    if (left >= right) return null;

    // Allow up to 2 leading spaces after `inner_left` (e.g. `│ > `, ` > `).
    const scan_limit = @min(left + 3, right);
    var leader_x: ?usize = null;
    for (left..scan_limit) |x| {
        const c = cells[x];
        if (c.wide == .spacer_tail or c.wide == .spacer_head) continue;
        if (isBlankCell(c)) continue;
        leader_x = x;
        break;
    }

    const lx = leader_x orelse return null;
    const leader_cp = cells[lx].codepoint();
    if (!isPromptLeaderChar(leader_cp)) return null;

    var after_leader = lx + cells[lx].gridWidth();

    // Support repeated `>` prompts such as Python's `>>> `.
    if (leader_cp == '>') {
        var extra: usize = 0;
        while (extra < 2 and after_leader < right and cells[after_leader].codepoint() == '>') {
            after_leader += 1;
            extra += 1;
        }
    }

    // Prompt leaders must be followed by a space/empty separator (or sit at
    // `right`) so tokens like `>foo` or `$HOME` are not misclassified.
    if (after_leader >= right) return null;
    if (!isBlankCell(cells[after_leader])) return null;

    return .{
        .leader_x = lx,
        .content_left = @min(after_leader + 1, right),
    };
}

fn isBlankCell(cell: Cell) bool {
    if (cell.wide == .spacer_tail or cell.wide == .spacer_head) return false;
    return !cell.hasText() or cell.codepoint() == ' ';
}

fn isBlankRange(cells: []const Cell, lo: usize, hi: usize) bool {
    const start = @min(lo, cells.len);
    const end = @min(hi, cells.len);
    for (cells[start..end]) |c| {
        if (!isBlankCell(c)) return false;
    }
    return true;
}

fn firstNonSpaceInRange(cells: []const Cell, lo: usize, hi: usize) ?usize {
    const start = @min(lo, cells.len);
    const end = @min(hi, cells.len);
    for (start..end) |x| {
        const c = cells[x];
        if (c.wide == .spacer_tail or c.wide == .spacer_head) continue;
        if (!isBlankCell(c)) return x;
    }
    return null;
}

fn isPromptLeaderChar(cp: u21) bool {
    return switch (cp) {
        '>', // agy, Gemini CLI, Node/Python REPL
        '$', // bash / sh / zsh
        '%', // zsh / csh
        0x276F, // ❯ Claude Code / Starship
        0x203A, // › Codex CLI
        0x00BB, // » TraeCli / REPLs
        0x279C, // ➜ Oh-My-Zsh / modern prompts
        0x2192, // → arrow prompt
        0x25B6, // ▶ play prompt
        0x25B8, // ▸ small triangle prompt
        0x03BB, // λ lambda prompt
        => true,
        else => false,
    };
}

fn isHorizontalRuleChar(cp: u21) bool {
    return switch (cp) {
        0x2500, // ─
        0x2501, // ━
        0x2504, // ┄
        0x2505, // ┅
        0x2508, // ┈
        0x2509, // ┉
        0x254C, // ╌
        0x254D, // ╍
        0x2550, // ═
        0x2581, // ▁
        0x2594, // ▔
        => true,
        else => false,
    };
}

fn isHorizontalBorderCorner(cp: u21) bool {
    return switch (cp) {
        0x250C,
        0x250F,
        0x2510,
        0x2513, // ┌ ┏ ┐ ┓
        0x2514,
        0x2517,
        0x2518,
        0x251B, // └ ┗ ┘ ┛
        0x251C,
        0x2523,
        0x2524,
        0x252B, // ├ ┣ ┤ ┫
        0x2554,
        0x2557,
        0x255A,
        0x255D, // ╔ ╗ ╚ ╝
        0x2560,
        0x2563, // ╠ ╣
        0x256D,
        0x256E,
        0x256F,
        0x2570, // ╭ ╮ ╯ ╰
        => true,
        else => false,
    };
}

fn isVerticalBorderChar(cp: u21) bool {
    return switch (cp) {
        0x2502, // │
        0x2503, // ┃
        0x2551, // ║
        0x258C, // ▌
        0x258D, // ▍
        0x258E, // ▎
        0x258F, // ▏
        => true,
        else => false,
    };
}

fn isCjkCodepoint(cp: u21) bool {
    return switch (cp) {
        0x3000...0x303F, // CJK Symbols and Punctuation
        0x3040...0x30FF, // Hiragana & Katakana
        0x3100...0x312F, // Bopomofo
        0x31A0...0x31BF,
        0x31F0...0x31FF,
        0x3400...0x4DBF, // CJK Extension A
        0x4E00...0x9FFF, // CJK Unified Ideographs
        0xAC00...0xD7AF, // Hangul Syllables
        0xF900...0xFAFF, // CJK Compatibility Ideographs
        0xFE10...0xFE1F,
        0xFE30...0xFE6B,
        0xFF01...0xFF65, // Fullwidth forms
        0x20000...0x323AF, // CJK Extensions B..I
        => true,
        else => false,
    };
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

fn setCursorAt(s: *Screen, x: usize, y: usize) void {
    s.cursor.pending_wrap = false;
    s.cursorAbsolute(@intCast(x), @intCast(y));
}

fn writeRowAt(s: *Screen, y: usize, text: []const u8) !void {
    setCursorAt(s, 0, y);
    try s.testWriteString(text);
    s.cursor.pending_wrap = false;
}

test "cursor_click: same row CJK and spacer_tail normalization" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{
        .cols = 30,
        .rows = 5,
        .max_scrollback_bytes = 0,
    });
    defer s.deinit();

    // "> 你好世界" -> cols: '>'=0, ' '=1, 你=2..3, 好=4..5, 世=6..7, 界=8..9
    try writeRowAt(&s, 0, "> 你好世界");

    // Cursor on 界 (col 8), click right half (spacer_tail, col 3) of 你.
    s.cursorAbsolute(8, 0);
    const click_ni_tail = s.pages.pin(.{ .active = .{ .x = 3, .y = 0 } }).?;
    try testing.expectEqual(Move{ .left = 3 }, resolve(&s, click_ni_tail));

    // Clicking the spacer_tail of the cursor's own wide char is a no-op.
    const click_jie_tail = s.pages.pin(.{ .active = .{ .x = 9, .y = 0 } }).?;
    try testing.expectEqual(Move.zero, resolve(&s, click_jie_tail));

    // Clicking on '>' (col 0) clamps to input start (col 2, 你).
    const click_gutter = s.pages.pin(.{ .active = .{ .x = 0, .y = 0 } }).?;
    try testing.expectEqual(Move{ .left = 3 }, resolve(&s, click_gutter));

    // Clicking empty area past EOL moves to EOL (col 10) without flooding.
    const click_past_eol = s.pages.pin(.{ .active = .{ .x = 25, .y = 0 } }).?;
    try testing.expectEqual(Move{ .right = 1 }, resolve(&s, click_past_eol));

    // Cursor already at EOL (col 10) with space-padded TUI row -> no stray moves.
    try writeRowAt(&s, 0, "> 你好世界                ");
    s.cursorAbsolute(10, 0);
    try testing.expectEqual(Move.zero, resolve(&s, click_past_eol));
}

test "cursor_click: agy wrapped 3-row CJK input moves accurately up and down" {
    const testing = std.testing;
    // Mirror the real agy input box: 20-col terminal, horizontal rules at row 1
    // and row 5, prompt "> " + 8 CJK chars (cols 2..18, 2-col right margin)
    // soft-wrapping across 3 rows.
    var s = try Screen.init(testing.io, testing.allocator, .{
        .cols = 20,
        .rows = 8,
        .max_scrollback_bytes = 0,
    });
    defer s.deinit();

    try writeRowAt(&s, 0, "Tip: Use /diff");
    try writeRowAt(&s, 1, "────────────────────");
    try writeRowAt(&s, 2, "> 一二三四五六七八");
    try writeRowAt(&s, 3, "  甲乙丙丁戊己庚辛");
    try writeRowAt(&s, 4, "  天地玄黄");
    try writeRowAt(&s, 5, "────────── ctx 78% ─");
    try writeRowAt(&s, 6, "esc to cancel");

    // Verify row.wrap is false (explicit TUI positioning, not terminal wrap).
    try testing.expect(!s.pages.pin(.{ .active = .{ .x = 0, .y = 2 } }).?.rowAndCell().row.wrap);

    // Cursor on 黄 (row 4, col 8 -> index 8 + 8 + 3 = 19).
    // Click on 一 (row 2, col 2 -> index 0): distance = 19 left.
    s.cursorAbsolute(8, 4);
    try testing.expectEqual(
        Move{ .left = 19 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 2, .y = 2 } }).?),
    );

    // Click on 八 right-half spacer (row 2, col 17 -> index 7): 19 - 7 = 12 left.
    try testing.expectEqual(
        Move{ .left = 12 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 17, .y = 2 } }).?),
    );

    // Click on 丙 (row 3, col 6 -> index 10): 19 - 10 = 9 left.
    try testing.expectEqual(
        Move{ .left = 9 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 6, .y = 3 } }).?),
    );

    // Move downward: cursor on 一 (row 2, col 2 -> index 0).
    // Click on 黄 (row 4, col 8 -> index 19): 19 right.
    s.cursorAbsolute(2, 2);
    try testing.expectEqual(
        Move{ .right = 19 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 8, .y = 4 } }).?),
    );

    // Click past EOL on row 4 (col 18 -> EOF index 20): 20 right.
    try testing.expectEqual(
        Move{ .right = 20 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 18, .y = 4 } }).?),
    );

    // Clicking outside the input box MUST NOT move.
    s.cursorAbsolute(8, 4);
    // Above top divider rule (command output)
    try testing.expectEqual(
        Move.zero,
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 4, .y = 0 } }).?),
    );
    // On top or bottom divider rule
    try testing.expectEqual(
        Move.zero,
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 5, .y = 1 } }).?),
    );
    try testing.expectEqual(
        Move.zero,
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 12, .y = 5 } }).?),
    );
    // Status footer below bottom divider rule
    try testing.expectEqual(
        Move.zero,
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 4, .y = 6 } }).?),
    );
}

test "cursor_click: TUI explicit hard newlines including blank middle row" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{
        .cols = 40,
        .rows = 8,
        .max_scrollback_bytes = 0,
    });
    defer s.deinit();

    // Buffer: "abc\n\ndef" (indices: a=0 b=1 c=2 \n=3 \n=4 d=5 e=6 f=7)
    try writeRowAt(&s, 0, "────────────────────────────────────────");
    try writeRowAt(&s, 1, "> abc");
    try writeRowAt(&s, 2, "  ");
    try writeRowAt(&s, 3, "  def");
    try writeRowAt(&s, 4, "────────────────────────────────────────");

    // Cursor on 'e' (row 3, col 3 -> index 6). Click 'b' (row 1, col 3 -> index 1).
    s.cursorAbsolute(3, 3);
    try testing.expectEqual(
        Move{ .left = 5 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 3, .y = 1 } }).?),
    );

    // Click EOL of row 1 (col 20 -> clamps to index 3): 6 - 3 = 3 left.
    try testing.expectEqual(
        Move{ .left = 3 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 20, .y = 1 } }).?),
    );

    // Cursor on 'a' (row 1, col 2 -> index 0). Click blank row 2 -> index 4 (4 right).
    s.cursorAbsolute(2, 1);
    try testing.expectEqual(
        Move{ .right = 4 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 5, .y = 2 } }).?),
    );
}

test "cursor_click: English word-wrap vs continuous URL wrap" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{
        .cols = 22,
        .rows = 10,
        .max_scrollback_bytes = 0,
    });
    defer s.deinit();

    // Case 1: Word-wrap where "across" lands on the exact right margin (col 22),
    // eliding the space before "the" -> boundary_step = 1.
    // Buffer: "fox jumps over across the"
    // Row 1: "> fox jumps over across" (wait: 2 + 20 = 22 -> "fox jumps the across" = 20)
    try writeRowAt(&s, 0, "──────────────────────");
    try writeRowAt(&s, 1, "> fox jumps the across");
    try writeRowAt(&s, 2, "  meadow");
    try writeRowAt(&s, 3, "──────────────────────");

    // Cursor on 'm' (row 2, col 2 -> index 20 + 1 = 21).
    // Click 's' (row 1, col 21 -> index 19): 21 - 19 = 2 left (skips elided space).
    s.cursorAbsolute(2, 2);
    try testing.expectEqual(
        Move{ .left = 2 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 21, .y = 1 } }).?),
    );

    // Case 2: Continuous URL filling the row with no spaces -> boundary_step = 0.
    try writeRowAt(&s, 5, "──────────────────────");
    try writeRowAt(&s, 6, "> https://example.com/");
    try writeRowAt(&s, 7, "  abcdef");
    try writeRowAt(&s, 8, "──────────────────────");

    // Cursor on 'a' (row 7, col 2). Click '/' (row 6, col 21): 1 left (no space).
    s.cursorAbsolute(2, 7);
    try testing.expectEqual(
        Move{ .left = 1 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 21, .y = 6 } }).?),
    );
}

test "cursor_click: bordered box (Gemini CLI / Ink style)" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{
        .cols = 24,
        .rows = 6,
        .max_scrollback_bytes = 0,
    });
    defer s.deinit();

    try writeRowAt(&s, 0, "╭──────────────────────╮");
    try writeRowAt(&s, 1, "│ > 你好世界一二三四五 │");
    try writeRowAt(&s, 2, "│   六七八             │");
    try writeRowAt(&s, 3, "╰──────────────────────╯");

    // Row 1 text: cols 4..22 (9 CJK chars). Row 2 text: cols 4..10 (3 CJK chars).
    // Cursor on 八 (row 2, col 8 -> index 9 + 2 = 11).
    // Click 你 (row 1, col 4 -> index 0): 11 left.
    s.cursorAbsolute(8, 2);
    try testing.expectEqual(
        Move{ .left = 11 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 4, .y = 1 } }).?),
    );

    // Clicking the left/right box border itself is ignored.
    try testing.expectEqual(
        Move.zero,
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 0, .y = 1 } }).?),
    );
    try testing.expectEqual(
        Move.zero,
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 23, .y = 1 } }).?),
    );
}

test "cursor_click: terminal auto-wrap chain without OSC 133" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{
        .cols = 12,
        .rows = 5,
        .max_scrollback_bytes = 0,
    });
    defer s.deinit();

    // Write "$ 你好世界一二三四" naturally so Ghostty sets row.wrap = true.
    // Row 0 (cols 12): "$ "(2) + 你(2)好(2)世(2)界(2)一(2) = 12 cols, wrap=true
    // Row 1 (cols 12): 二(2)三(2)四(2) = 6 cols
    s.cursorAbsolute(0, 0);
    try s.testWriteString("$ 你好世界一二三四");
    try testing.expect(s.pages.pin(.{ .active = .{ .x = 0, .y = 0 } }).?.rowAndCell().row.wrap);

    // Cursor is at EOF on row 1 col 6 (index 8 after "$ ").
    // Click 你 (row 0, col 2 -> index 0): 8 left.
    try testing.expectEqual(
        Move{ .left = 8 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 2, .y = 0 } }).?),
    );
}

test "cursor_click: rejects crossing sibling prompts or empty space below unbordered prompt" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{
        .cols = 30,
        .rows = 6,
        .max_scrollback_bytes = 0,
    });
    defer s.deinit();

    try writeRowAt(&s, 0, "$ ls -la");
    try writeRowAt(&s, 1, "$ echo hello");

    // Cursor on row 1; clicking sibling prompt row 0 must be rejected.
    s.cursorAbsolute(12, 1);
    try testing.expectEqual(
        Move.zero,
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 3, .y = 0 } }).?),
    );

    // Clicking empty terminal space below an unbordered prompt must be rejected.
    try testing.expectEqual(
        Move.zero,
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 5, .y = 3 } }).?),
    );
}

test "cursor_click: markdown blockquote on continuation row stays inside prompt block" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{
        .cols = 40,
        .rows = 6,
        .max_scrollback_bytes = 0,
    });
    defer s.deinit();

    try writeRowAt(&s, 0, "────────────────────────────────────────");
    try writeRowAt(&s, 1, "> note:");
    try writeRowAt(&s, 2, "  > quoted");
    try writeRowAt(&s, 3, "  done");
    try writeRowAt(&s, 4, "────────────────────────────────────────");

    // Buffer: "note:\n> quoted\ndone"
    // Row 1 len=5, boundary=1; Row 2 len=8, boundary=1; Row 3 "done" ('d'=15, 'o'=16)
    setCursorAt(&s, 3, 3); // on 'o' (index 16)
    try testing.expectEqual(
        Move{ .left = 16 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 2, .y = 1 } }).?),
    );
}

test "cursor_click: 80-col agy screenshot layout (38+38+15 CJK with 1-col odd margin)" {
    const testing = std.testing;
    // 79-col terminal: rule spans 0..79, prompt "> " (2 cols) + 38 CJK chars
    // (76 cols) = col 78 (1 leftover col that cannot fit the next 2-col CJK).
    var s = try Screen.init(testing.io, testing.allocator, .{
        .cols = 79,
        .rows = 8,
        .max_scrollback_bytes = 0,
    });
    defer s.deinit();

    try writeRowAt(&s, 0, "Tip: Use /diff to view uncommitted changes in your workspace.");
    try writeRowAt(&s, 1, "───────────────────────────────────────────────────────────────────────────────");
    try writeRowAt(&s, 2, "> 一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十一二三四五六七八");
    try writeRowAt(&s, 3, "  甲乙丙丁戊己庚辛壬癸甲乙丙丁戊己庚辛壬癸甲乙丙丁戊己庚辛壬癸甲乙丙丁戊己庚辛");
    try writeRowAt(&s, 4, "  天地玄黄宇宙洪荒日月盈昃辰宿了");
    try writeRowAt(&s, 5, "────────────────────────────────────────────────────────────────── ctx 78% ──");
    try writeRowAt(&s, 6, "esc to cancel                                     auto · Gemini Neon · xhigh");

    // Cursor on 了 (row 4, col 30 -> index 38 + 38 + 14 = 90).
    setCursorAt(&s, 30, 4);
    // Click on first char 一 (row 2, col 2 -> index 0): 90 left.
    try testing.expectEqual(
        Move{ .left = 90 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 2, .y = 2 } }).?),
    );
    // Click on last char of row 3 辛 (row 3, col 76 -> index 38 + 37 = 75): 15 left.
    try testing.expectEqual(
        Move{ .left = 15 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 76, .y = 3 } }).?),
    );
    // Cursor at EOF (row 4, col 32 -> index 91), click 辛 (row 3, col 76 -> index 75): 16 left.
    setCursorAt(&s, 32, 4);
    try testing.expectEqual(
        Move{ .left = 16 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 76, .y = 3 } }).?),
    );
    // Click status bar below bottom rule -> zero.
    try testing.expectEqual(
        Move.zero,
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 50, .y = 6 } }).?),
    );
}

test "cursor_click: enclosed unindented TUI wrap and scrolled agy viewport" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{
        .cols = 20,
        .rows = 10,
        .max_scrollback_bytes = 0,
    });
    defer s.deinit();

    // Case 1: Enclosed unindented continuation (Claude Code 0-indent style).
    // Row 1: "❯ "(2) + 9 CJK(18) = 20 cols. Row 2: 3 CJK starting at col 0.
    try writeRowAt(&s, 0, "────────────────────");
    try writeRowAt(&s, 1, "❯ 一二三四五六七八九");
    try writeRowAt(&s, 2, "甲乙丙");
    try writeRowAt(&s, 3, "────────────────────");

    setCursorAt(&s, 4, 2); // on 丙 (index 9 + 2 = 11)
    try testing.expectEqual(
        Move{ .left = 11 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 2, .y = 1 } }).?),
    );

    // Case 2: Scrolled agy viewport (prompt "> " scrolled out, only "  " rows visible).
    try writeRowAt(&s, 5, "────────────────────");
    try writeRowAt(&s, 6, "  一二三四五六七八九");
    try writeRowAt(&s, 7, "  甲乙丙");
    try writeRowAt(&s, 8, "────────── ctx 78% ─");

    setCursorAt(&s, 6, 7); // on 丙 (index 9 + 2 = 11)
    try testing.expectEqual(
        Move{ .left = 11 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 2, .y = 6 } }).?),
    );
}

test "cursor_click: mixed ASCII+CJK odd-column wrap and code-indented newline" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{
        .cols = 20,
        .rows = 10,
        .max_scrollback_bytes = 0,
    });
    defer s.deinit();

    // Odd-col wrap: Row 1 has "> "(2) + "abc"(3) + 7 CJK(14) = col 19 (1 col left < 2).
    // Row 2 starts with 2-col CJK "甲" -> soft wrap (boundary_step = 0).
    try writeRowAt(&s, 0, "────────────────────");
    try writeRowAt(&s, 1, "> abc一二三四五六七");
    try writeRowAt(&s, 2, "  甲乙");
    try writeRowAt(&s, 3, "────────────────────");

    // Cursor on 乙 (row 2, col 4 -> index 3 + 7 + 1 = 11). Click 'a' (row 1, col 2 -> index 0).
    setCursorAt(&s, 4, 2);
    try testing.expectEqual(
        Move{ .left = 11 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 2, .y = 1 } }).?),
    );

    // Code-indented hard newline: "> def f():\n    x" (2 gutter spaces + 4 code spaces).
    try writeRowAt(&s, 5, "────────────────────");
    try writeRowAt(&s, 6, "> def f():");
    try writeRowAt(&s, 7, "      x");
    try writeRowAt(&s, 8, "────────────────────");

    // Buffer: "def f():" (8) + "\n" (1) + "    " (4) + "x" -> 'x' is index 13.
    setCursorAt(&s, 6, 7); // on 'x'
    try testing.expectEqual(
        Move{ .left = 13 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 2, .y = 6 } }).?),
    );
}

test "cursor_click: same-row continuation gutter clamps and mixed soft+hard wrap" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{
        .cols = 20,
        .rows = 8,
        .max_scrollback_bytes = 0,
    });
    defer s.deinit();

    // Row 1 soft-wraps into row 2 (8 CJK -> col 18, 2-col margin);
    // Row 2 has an explicit hard newline before row 3 ("天地").
    try writeRowAt(&s, 0, "────────────────────");
    try writeRowAt(&s, 1, "> 一二三四五六七八");
    try writeRowAt(&s, 2, "  甲乙");
    try writeRowAt(&s, 3, "  天地");
    try writeRowAt(&s, 4, "────────── ctx 78% ─");

    // Same-row click on the `  ` gutter (col 0) of continuation row 3 clamps
    // to col 2 (天) instead of counting the 2 gutter spaces and overshooting.
    setCursorAt(&s, 4, 3); // on 地
    try testing.expectEqual(
        Move{ .left = 1 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 0, .y = 3 } }).?),
    );

    // Cross-row move across mixed soft-wrap (0) + hard-newline (1):
    // Buffer: "一..八"(8) + soft(0) + "甲乙"(2) + "\n"(1) + "天地" (天=11, 地=12).
    // From 地 (index 12) to 一 (index 0): 12 left.
    try testing.expectEqual(
        Move{ .left = 12 },
        resolve(&s, s.pages.pin(.{ .active = .{ .x = 2, .y = 1 } }).?),
    );
}
