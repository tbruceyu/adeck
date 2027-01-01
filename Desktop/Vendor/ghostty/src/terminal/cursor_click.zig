//! App-agnostic click-to-move cursor resolution for primary-screen terminals
//! and TUI input boxes when OSC 133 semantic prompt tracking is unavailable.
//!
//! Supports same-row clicks, terminal auto-wrapped lines (`row.wrap == true`),
//! and TUI multi-line input blocks (`agy`, Claude Code, Codex, Gemini CLI,
//! OpenCode, TraeCli). Always resolves to horizontal arrow-key counts (`left`
//! or `right`, never vertical arrows) and conservatively returns `.zero`
//! outside the cursor's editable input region.

const std = @import("std");
const pagepkg = @import("page.zig");
const PageList = @import("PageList.zig");
const Screen = @import("Screen.zig");

const Cell = pagepkg.Cell;
const Pin = PageList.Pin;

/// Maximum vertical span (in visual rows) between cursor and click.
pub const max_row_span: usize = 24;

/// Maximum rows scanned above/below the cursor..click span to find enclosing
/// divider rules, box borders, or the prompt-start row.
const context_scan_rows: usize = 24;

const max_block_rows: usize = max_row_span + 1 + context_scan_rows * 2;

/// Resulting horizontal arrow-key count to move the caret from cursor to click.
pub const Move = struct {
    left: usize = 0,
    right: usize = 0,

    pub const zero: Move = .{};

    pub inline fn isZero(self: Move) bool {
        return self.left == 0 and self.right == 0;
    }
};

const HorizontalRule = struct { left: usize, right: usize };
const PromptPrefix = struct { leader_x: usize, content_left: usize };
const PromptMatch = struct { row_idx: usize, prefix: PromptPrefix };
const ScanDir = enum { up, down };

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
    has_leading_space: bool,
    first_glyph_width: usize,
    first_is_wide_or_cjk: bool,
    last_is_wide_or_cjk: bool,
    last_cp: u21,
    has_internal_space: bool,
    first_token_cols: usize,
    last_token_cols: usize,
};

const BlockLayout = struct {
    top_idx: usize,
    bot_idx: usize,
    prompt_idx: ?usize,
    prompt_left: usize,
    cont_left: usize,

    fn contentLeft(self: BlockLayout, row_idx: usize) usize {
        if (self.prompt_idx) |p| {
            if (row_idx == p) return self.prompt_left;
        }
        return self.cont_left;
    }
};

/// Resolve the horizontal arrow-key movement needed to move the active cursor
/// on `screen` to `click_pin` without OSC 133 prompt metadata.
pub fn resolve(screen: *const Screen, click_pin: Pin) Move {
    const cursor_pin = screen.cursor.page_pin.*;

    if (cursor_pin.node == click_pin.node and cursor_pin.y == click_pin.y) {
        return resolveSameRow(screen, cursor_pin, click_pin);
    }

    var span_pins: [max_row_span + 1]Pin = undefined;
    const span = collectSpan(cursor_pin, click_pin, &span_pins) orelse return .zero;
    const rows = span_pins[0..span.len];

    if (isTerminalWrapChain(rows)) {
        return resolveTerminalWrapChain(screen, rows, span.cursor_idx, span.click_idx, cursor_pin, click_pin);
    }

    return resolveTuiBlock(screen, rows, span.cursor_idx, span.click_idx, cursor_pin, click_pin);
}

const SpanInfo = struct { len: usize, cursor_idx: usize, click_idx: usize };

fn collectSpan(cursor_pin: Pin, click_pin: Pin, out: *[max_row_span + 1]Pin) ?SpanInfo {
    // Walk down from cursor_pin (click below cursor).
    var cur = cursor_pin;
    cur.x = 0;
    out[0] = cur;
    for (1..max_row_span + 1) |steps| {
        const next = cur.down(1) orelse break;
        out[steps] = next;
        if (next.node == click_pin.node and next.y == click_pin.y) {
            return .{ .len = steps + 1, .cursor_idx = 0, .click_idx = steps };
        }
        cur = next;
    }

    // Walk up from cursor_pin (click above cursor).
    var rev: [max_row_span + 1]Pin = undefined;
    cur = cursor_pin;
    cur.x = 0;
    rev[0] = cur;
    for (1..max_row_span + 1) |steps| {
        const prev = cur.up(1) orelse break;
        rev[steps] = prev;
        if (prev.node == click_pin.node and prev.y == click_pin.y) {
            const len = steps + 1;
            for (0..len) |i| out[i] = rev[len - 1 - i];
            return .{ .len = len, .cursor_idx = steps, .click_idx = 0 };
        }
        cur = prev;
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

fn resolveSameRow(screen: *const Screen, cursor_pin: Pin, click_pin: Pin) Move {
    const rac = cursor_pin.rowAndCell();
    const cells = rowCells(cursor_pin);
    if (cells.len == 0 or detectHorizontalRule(cells) != null) return .zero;

    const cursor_x = normalizedCursorX(cells, cursor_pin.x, screen.cursor.pending_wrap);
    const click_x = normalizedClickX(cells, click_pin.x);
    if (click_x == cursor_x) return .zero;

    var borders = detectBorders(&.{cursor_pin});
    if (borders.left_col) |lcol| {
        if (cursor_x <= lcol) {
            borders.left_col = null;
            borders.inner_left = 0;
        } else if (click_x <= lcol) {
            return .zero;
        }
    }
    if (borders.right_col) |rcol| {
        if (cursor_x >= rcol) {
            borders.right_col = null;
            borders.inner_right = cells.len;
        } else if (click_x >= rcol) {
            return .zero;
        }
    }

    const content_left = inferSameRowContentLeft(cursor_pin, cells, borders, cursor_x);
    const row_end = computeRowEnd(cells, content_left, borders.inner_right, rac.row.wrap, cursor_x);
    const eff_cursor = std.math.clamp(cursor_x, content_left, row_end);
    const eff_click = std.math.clamp(click_x, content_left, row_end);
    if (eff_click == eff_cursor) return .zero;

    const moves = countCaretStops(cells, @min(eff_cursor, eff_click), @max(eff_cursor, eff_click), rac.row.wrap);
    if (moves == 0) return .zero;
    return if (eff_click > eff_cursor) .{ .right = moves } else .{ .left = moves };
}

fn inferSameRowContentLeft(
    cursor_pin: Pin,
    cells: []const Cell,
    borders: VerticalBorders,
    cursor_x: usize,
) usize {
    var content_left = borders.inner_left;
    if (borders.left_col != null and content_left < borders.inner_right and
        isBlank(cells[content_left]) and cursor_x >= content_left + 1)
    {
        content_left += 1;
    }

    const own_prefix = detectPromptPrefix(cells, borders.inner_left, borders.inner_right);
    if (own_prefix) |p| {
        if (p.leader_x == borders.inner_left) {
            return if (cursor_x >= p.content_left) p.content_left else content_left;
        }
    }

    // Only scan upward when this row starts with blank gutter cells (e.g. a
    // TUI continuation row like `  text` or `  > quote`).
    if (cursor_x > borders.inner_left and borders.inner_left < borders.inner_right and
        isBlank(cells[borders.inner_left]))
    {
        var above_rev: [context_scan_rows]Pin = undefined;
        const scan = scanContext(cursor_pin, .up, borders, &above_rev);
        var window: [context_scan_rows + 1]Pin = undefined;
        for (0..scan.len) |i| window[i] = above_rev[scan.len - 1 - i];
        window[scan.len] = cursor_pin;

        if (findPromptRow(window[0 .. scan.len + 1], scan.len, borders.inner_left, borders.inner_right)) |pm| {
            if (pm.row_idx < scan.len and pm.prefix.content_left <= cursor_x) {
                var all_indented = true;
                for (pm.row_idx + 1..scan.len + 1) |r| {
                    if (!isBlankRange(rowCells(window[r]), borders.inner_left, pm.prefix.content_left)) {
                        all_indented = false;
                        break;
                    }
                }
                if (all_indented) return pm.prefix.content_left;
            }
        }
    }

    if (own_prefix) |p| {
        if (cursor_x >= p.content_left) return p.content_left;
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
    const cursor_cells = rowCells(rows[cursor_idx]);
    const click_cells = rowCells(rows[click_idx]);
    const cursor_x = normalizedCursorX(cursor_cells, cursor_pin.x, screen.cursor.pending_wrap);
    const click_x = normalizedClickX(click_cells, click_pin.x);

    var top_left: usize = 0;
    if (!rows[0].rowAndCell().row.wrap_continuation) {
        const top_cells = rowCells(rows[0]);
        if (detectPromptPrefix(top_cells, 0, top_cells.len)) |p| {
            if (cursor_idx > 0 or cursor_x >= p.content_left) top_left = p.content_left;
        }
    }

    var metrics: [max_row_span + 1]RowMetrics = undefined;
    for (rows, 0..) |row_pin, i| {
        const rac = row_pin.rowAndCell();
        const cells = row_pin.node.page().getCells(rac.row);
        metrics[i] = analyzeRow(
            cells,
            if (i == 0) top_left else 0,
            cells.len,
            rac.row.wrap,
            if (i == cursor_idx) cursor_x else null,
        );
    }

    return sumSpanMoves(
        metrics[0..rows.len],
        cursor_idx,
        click_idx,
        rowCaretOffset(cursor_cells, metrics[cursor_idx], cursor_x),
        rowCaretOffset(click_cells, metrics[click_idx], click_x),
        cursor_cells.len,
    );
}

fn resolveTuiBlock(
    screen: *const Screen,
    span_rows: []const Pin,
    span_cursor_idx: usize,
    span_click_idx: usize,
    cursor_pin: Pin,
    click_pin: Pin,
) Move {
    for (span_rows) |p| {
        if (detectHorizontalRule(rowCells(p)) != null) return .zero;
    }

    const borders = detectBorders(span_rows);
    const cursor_cells = rowCells(span_rows[span_cursor_idx]);
    const click_cells = rowCells(span_rows[span_click_idx]);
    const cursor_x = normalizedCursorX(cursor_cells, cursor_pin.x, screen.cursor.pending_wrap);
    const click_x = normalizedClickX(click_cells, click_pin.x);

    if (borders.left_col) |lcol| {
        if (cursor_x <= lcol or click_x <= lcol) return .zero;
    }
    if (borders.right_col) |rcol| {
        if (cursor_x >= rcol or click_x >= rcol) return .zero;
    }

    var above_rev: [context_scan_rows]Pin = undefined;
    var below: [context_scan_rows]Pin = undefined;
    const up_scan = scanContext(span_rows[0], .up, borders, &above_rev);
    const dn_scan = scanContext(span_rows[span_rows.len - 1], .down, borders, &below);

    var block_pins: [max_block_rows]Pin = undefined;
    for (0..up_scan.len) |i| block_pins[i] = above_rev[up_scan.len - 1 - i];
    const span_offset = up_scan.len;
    @memcpy(block_pins[span_offset .. span_offset + span_rows.len], span_rows);
    @memcpy(block_pins[span_offset + span_rows.len .. span_offset + span_rows.len + dn_scan.len], below[0..dn_scan.len]);
    const block = block_pins[0 .. span_offset + span_rows.len + dn_scan.len];

    const cursor_idx = span_offset + span_cursor_idx;
    const click_idx = span_offset + span_click_idx;
    const is_enclosed = (up_scan.rule != null and dn_scan.rule != null) or
        (borders.left_col != null and borders.right_col != null);

    const layout = resolveBlockLayout(
        block,
        cursor_idx,
        click_idx,
        cursor_x,
        borders,
        is_enclosed,
    ) orelse return .zero;

    var box_right = borders.inner_right;
    if (borders.right_col == null) {
        const rule_right = @max(
            if (up_scan.rule) |r| r.right else 0,
            if (dn_scan.rule) |r| r.right else 0,
        );
        if (rule_right > borders.inner_left) box_right = @min(borders.inner_right, rule_right);
    }

    var block_max_end: usize = 0;
    var has_non_empty_below = false;
    var span_metrics: [max_row_span + 1]RowMetrics = undefined;
    for (layout.top_idx..layout.bot_idx + 1) |r| {
        const rac = block[r].rowAndCell();
        const cells = block[r].node.page().getCells(rac.row);
        const m = analyzeRow(
            cells,
            layout.contentLeft(r),
            @min(box_right, cells.len),
            rac.row.wrap,
            if (r == cursor_idx) cursor_x else null,
        );
        if (m.char_count > 0) {
            block_max_end = @max(block_max_end, m.row_end);
            if (r > click_idx) has_non_empty_below = true;
        }
        if (r >= span_offset and r < span_offset + span_rows.len) {
            span_metrics[r - span_offset] = m;
        }
    }

    // Reject empty space below an unbordered prompt unless real input follows.
    if (click_idx > cursor_idx and span_metrics[span_click_idx].char_count == 0) {
        if (dn_scan.rule == null and !(borders.left_col != null and borders.right_col != null) and !has_non_empty_below) {
            return .zero;
        }
    }

    const soft_margin = @min(@as(usize, 3), box_right / 4);
    const effective_right = if (block_max_end > 0 and block_max_end + soft_margin >= box_right)
        block_max_end
    else
        box_right;

    return sumSpanMoves(
        span_metrics[0..span_rows.len],
        span_cursor_idx,
        span_click_idx,
        rowCaretOffset(cursor_cells, span_metrics[span_cursor_idx], cursor_x),
        rowCaretOffset(click_cells, span_metrics[span_click_idx], click_x),
        effective_right,
    );
}

fn resolveBlockLayout(
    block: []const Pin,
    cursor_idx: usize,
    click_idx: usize,
    cursor_x: usize,
    borders: VerticalBorders,
    is_enclosed: bool,
) ?BlockLayout {
    const span_hi = @max(cursor_idx, click_idx);
    const prompt_match = findPromptRow(block, cursor_idx, borders.inner_left, borders.inner_right);

    if (prompt_match) |pm| {
        if (click_idx < pm.row_idx) return null;

        // Refuse to cross a second sibling prompt below `pm.row_idx`.
        var all_indented = true;
        for (pm.row_idx + 1..span_hi + 1) |r| {
            const cells = rowCells(block[r]);
            if (detectPromptPrefix(cells, borders.inner_left, borders.inner_right)) |other| {
                if (other.leader_x <= pm.prefix.leader_x) return null;
            }
            if (!isBlankRange(cells, borders.inner_left, pm.prefix.content_left)) {
                all_indented = false;
            }
        }

        if (all_indented) {
            var bot = span_hi;
            for (span_hi + 1..block.len) |r| {
                const cells = rowCells(block[r]);
                if (detectPromptPrefix(cells, borders.inner_left, borders.inner_right)) |other| {
                    if (other.leader_x <= pm.prefix.leader_x) break;
                }
                if (!isBlankRange(cells, borders.inner_left, pm.prefix.content_left)) break;
                bot = r;
            }
            return .{
                .top_idx = pm.row_idx,
                .bot_idx = bot,
                .prompt_idx = pm.row_idx,
                .prompt_left = pm.prefix.content_left,
                .cont_left = pm.prefix.content_left,
            };
        }

        if (!is_enclosed) return null;
        return .{
            .top_idx = pm.row_idx,
            .bot_idx = block.len - 1,
            .prompt_idx = pm.row_idx,
            .prompt_left = pm.prefix.content_left,
            .cont_left = inferBoxTextLeft(
                block[pm.row_idx + 1 ..],
                borders,
                if (cursor_idx > pm.row_idx) cursor_x else null,
                false,
            ),
        };
    }

    if (!is_enclosed) return null;
    const left = inferBoxTextLeft(block, borders, cursor_x, true);
    return .{
        .top_idx = 0,
        .bot_idx = block.len - 1,
        .prompt_idx = null,
        .prompt_left = left,
        .cont_left = left,
    };
}

fn sumSpanMoves(
    metrics: []const RowMetrics,
    cursor_idx: usize,
    click_idx: usize,
    cursor_off: usize,
    click_off: usize,
    effective_right: usize,
) Move {
    if (click_idx > cursor_idx) {
        var moves = metrics[cursor_idx].char_count - cursor_off;
        for (cursor_idx..click_idx) |i| {
            const upper = metrics[i];
            const lower = metrics[i + 1];
            const usable_w = if (effective_right > upper.content_left) effective_right - upper.content_left else 1;
            moves += boundaryStep(upper, lower, effective_right, usable_w);
            if (i + 1 < click_idx) moves += lower.char_count;
        }
        moves += click_off;
        return if (moves > 0) .{ .right = moves } else .zero;
    }

    var moves = cursor_off;
    var i = cursor_idx;
    while (i > click_idx) {
        i -= 1;
        const upper = metrics[i];
        const lower = metrics[i + 1];
        const usable_w = if (effective_right > upper.content_left) effective_right - upper.content_left else 1;
        moves += boundaryStep(upper, lower, effective_right, usable_w);
        if (i > click_idx) moves += upper.char_count;
    }
    moves += metrics[click_idx].char_count - click_off;
    return if (moves > 0) .{ .left = moves } else .zero;
}

/// Buffer-index step between `upper` and `lower`: `0` for character/CJK/URL
/// soft wraps, `1` for explicit hard newlines or elided English word-wrap spaces.
fn boundaryStep(upper: RowMetrics, lower: RowMetrics, effective_right: usize, usable_width: usize) usize {
    if (upper.terminal_wrap) return 0;
    if (upper.char_count == 0 or lower.char_count == 0) return 1;
    if (lower.has_leading_space and upper.row_end < effective_right) return 1;
    if (upper.row_end + lower.first_glyph_width <= effective_right) return 1;
    if (upper.last_is_wide_or_cjk or lower.first_is_wide_or_cjk) return 0;
    if (upper.last_cp == '-' or upper.last_cp == '/') return 0;
    if (upper.has_internal_space and upper.last_token_cols + lower.first_token_cols <= usable_width) return 1;
    return 0;
}

const ContextScan = struct { len: usize, rule: ?HorizontalRule };

fn scanContext(
    start_pin: Pin,
    dir: ScanDir,
    borders: VerticalBorders,
    out: *[context_scan_rows]Pin,
) ContextScan {
    var cur = start_pin;
    cur.x = 0;
    var len: usize = 0;
    while (len < context_scan_rows) {
        const next = (if (dir == .up) cur.up(1) else cur.down(1)) orelse break;
        const cells = rowCells(next);
        if (detectHorizontalRule(cells)) |rule| return .{ .len = len, .rule = rule };
        if (!matchesBorders(cells, borders)) break;
        out[len] = next;
        len += 1;
        cur = next;
    }
    return .{ .len = len, .rule = null };
}

fn findPromptRow(block: []const Pin, cursor_idx: usize, inner_left: usize, inner_right: usize) ?PromptMatch {
    var best: ?PromptMatch = null;
    var i: usize = cursor_idx + 1;
    while (i > 0) {
        i -= 1;
        const cells = rowCells(block[i]);
        if (detectPromptPrefix(cells, inner_left, inner_right)) |p| {
            if (best == null) {
                best = .{ .row_idx = i, .prefix = p };
                if (p.leader_x == inner_left) break;
            } else if (p.leader_x < best.?.prefix.leader_x and p.content_left <= best.?.prefix.leader_x) {
                best = .{ .row_idx = i, .prefix = p };
                if (p.leader_x == inner_left) break;
            } else {
                break;
            }
        } else if (best) |cur| {
            if (!isBlankRange(cells, inner_left, cur.prefix.leader_x)) break;
        }
    }
    return best;
}

fn inferBoxTextLeft(
    pins: []const Pin,
    borders: VerticalBorders,
    cursor_x: ?usize,
    allow_scrolled_gutter: bool,
) usize {
    var min_indent: ?usize = null;
    for (pins) |p| {
        if (firstNonSpace(rowCells(p), borders.inner_left, borders.inner_right)) |fx| {
            const d = fx - borders.inner_left;
            min_indent = if (min_indent) |cur| @min(cur, d) else d;
        }
    }
    const indent = min_indent orelse 0;
    const pad: usize = if (borders.left_col != null)
        if (allow_scrolled_gutter and indent == 3) 3 else if (indent >= 1) 1 else 0
    else if (allow_scrolled_gutter and indent == 2)
        2
    else
        0;
    const left = borders.inner_left + pad;
    return if (cursor_x) |cx| @min(left, cx) else left;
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

    var first_x: usize = row_end;
    var first_w: usize = 1;
    var first_wide = false;
    var last_wide = false;
    var last_cp: u21 = 0;
    var has_space = false;
    var first_tok: usize = 0;
    var last_tok: usize = 0;
    var in_first = false;
    var done_first = false;
    var saw_text = false;

    for (cells[left..row_end], left..) |cell, x| {
        if (cell.wide == .spacer_tail or cell.wide == .spacer_head) continue;
        const cp = cell.codepoint();
        if (!cell.hasText() or cp == ' ') {
            if (saw_text) {
                has_space = true;
                if (in_first) {
                    in_first = false;
                    done_first = true;
                }
                last_tok = 0;
            }
            continue;
        }
        const w: usize = cell.gridWidth();
        const wide = cell.wide == .wide or isCjkCodepoint(cp);
        if (!saw_text) {
            saw_text = true;
            first_x = x;
            first_w = w;
            first_wide = wide;
            in_first = true;
        }
        if (in_first and !done_first) first_tok += w;
        last_tok += w;
        last_wide = wide;
        last_cp = cp;
    }

    return .{
        .content_left = left,
        .row_end = row_end,
        .char_count = countCaretStops(cells, left, row_end, terminal_wrap),
        .terminal_wrap = terminal_wrap,
        .has_leading_space = saw_text and first_x > left,
        .first_glyph_width = first_w,
        .first_is_wide_or_cjk = first_wide,
        .last_is_wide_or_cjk = last_wide,
        .last_cp = last_cp,
        .has_internal_space = has_space,
        .first_token_cols = first_tok,
        .last_token_cols = last_tok,
    };
}

fn rowCaretOffset(cells: []const Cell, m: RowMetrics, raw_x: usize) usize {
    return countCaretStops(cells, m.content_left, std.math.clamp(raw_x, m.content_left, m.row_end), m.terminal_wrap);
}

fn normalizedClickX(cells: []const Cell, x: usize) usize {
    if (x < cells.len and cells[x].wide == .spacer_tail and x > 0) return x - 1;
    return @min(x, cells.len);
}

fn normalizedCursorX(cells: []const Cell, x: usize, pending_wrap: bool) usize {
    if (pending_wrap and cells.len > 0 and x + 1 == cells.len) return cells.len;
    return normalizedClickX(cells, x);
}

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
            if (c.wide == .spacer_head or (!c.hasText() and c.wide != .spacer_tail)) {
                end -= 1;
                continue;
            }
            break;
        }
        return if (cursor_x) |cx| @max(end, @min(cx, right)) else end;
    }

    var last_end = left;
    var unwritten: usize = 0;
    for (cells[left..right], left..) |c, x| {
        if (c.wide == .spacer_tail or c.wide == .spacer_head) continue;
        if (!c.hasText()) {
            unwritten += 1;
            if (last_end > left and unwritten >= 4) break;
            continue;
        }
        unwritten = 0;
        if (c.codepoint() != ' ') last_end = @min(x + c.gridWidth(), right);
    }

    if (cursor_x) |cx_raw| {
        const cx = @min(cx_raw, right);
        if (cx > last_end) {
            var all_written = true;
            for (cells[last_end..cx]) |c| {
                if (c.wide != .spacer_tail and c.wide != .spacer_head and !c.hasText()) {
                    all_written = false;
                    break;
                }
            }
            if (all_written or cx - last_end < 4) return cx;
        }
    }
    return last_end;
}

fn countCaretStops(cells: []const Cell, lo: usize, hi: usize, terminal_wrap: bool) usize {
    const start = @min(lo, cells.len);
    const end = @min(hi, cells.len);
    if (start >= end) return 0;

    var moves: usize = 0;
    var unwritten: usize = 0;
    for (cells[start..end]) |cell| {
        if (cell.wide == .spacer_tail or cell.wide == .spacer_head) continue;
        if (cell.hasText()) {
            if (unwritten > 0 and unwritten < 4) moves += unwritten;
            unwritten = 0;
            moves += 1;
        } else if (!terminal_wrap) {
            unwritten += 1;
        }
    }
    if (!terminal_wrap and unwritten > 0 and unwritten < 4) moves += unwritten;
    return moves;
}

fn detectBorders(rows: []const Pin) VerticalBorders {
    const first = rowCells(rows[0]);
    var result: VerticalBorders = .{ .inner_left = 0, .inner_right = first.len };
    if (first.len < 4) return result;

    if (firstNonSpace(first, 0, @min(@as(usize, 3), first.len))) |lcol| {
        if (isVerticalBorderChar(first[lcol].codepoint())) {
            var ok = true;
            for (rows[1..]) |p| {
                const c = rowCells(p);
                if (lcol >= c.len or !isVerticalBorderChar(c[lcol].codepoint()) or !isBlankRange(c, 0, lcol)) {
                    ok = false;
                    break;
                }
            }
            if (ok) {
                result.left_col = lcol;
                result.inner_left = lcol + 1;
            }
        }
    }

    var rcol_opt: ?usize = null;
    var x = first.len;
    while (x > first.len / 2) {
        x -= 1;
        if (first[x].wide == .spacer_tail or first[x].wide == .spacer_head or isBlank(first[x])) continue;
        if (isVerticalBorderChar(first[x].codepoint())) rcol_opt = x;
        break;
    }
    if (rcol_opt) |rcol| {
        var ok = rcol > result.inner_left;
        for (rows[1..]) |p| {
            if (!ok) break;
            const c = rowCells(p);
            if (rcol >= c.len or !isVerticalBorderChar(c[rcol].codepoint()) or !isBlankRange(c, rcol + 1, c.len)) {
                ok = false;
            }
        }
        if (ok) {
            result.right_col = rcol;
            result.inner_right = rcol;
        }
    }

    return result;
}

fn matchesBorders(cells: []const Cell, borders: VerticalBorders) bool {
    if (borders.left_col) |l| {
        if (l >= cells.len or !isVerticalBorderChar(cells[l].codepoint())) return false;
    }
    if (borders.right_col) |r| {
        if (r >= cells.len or !isVerticalBorderChar(cells[r].codepoint())) return false;
    }
    return true;
}

/// Detect horizontal divider rules (`────`, `──── ctx 78% ──`, `╭──╮`, `╰──╯`).
/// Fast-rejects non-rule rows on the very first non-space cell.
fn detectHorizontalRule(cells: []const Cell) ?HorizontalRule {
    if (cells.len < 6) return null;

    var first: ?usize = null;
    var last: usize = 0;
    var last_is_edge = false;
    var rule_chars: usize = 0;
    var cur_run: usize = 0;
    var max_run: usize = 0;

    for (cells, 0..) |c, x| {
        if (c.wide == .spacer_tail or c.wide == .spacer_head) continue;
        if (isBlank(c)) {
            cur_run = 0;
            continue;
        }
        const cp = c.codepoint();
        const is_rule = isHorizontalRuleChar(cp);
        const is_edge = is_rule or isHorizontalBorderCorner(cp);
        if (first == null) {
            if (!is_edge) return null;
            first = x;
        }
        last = x + c.gridWidth();
        last_is_edge = is_edge;
        if (is_rule) {
            rule_chars += 1;
            cur_run += 1;
            max_run = @max(max_run, cur_run);
        } else {
            cur_run = 0;
        }
    }

    const start = first orelse return null;
    const span = last - start;
    if (span * 2 < cells.len and span < 12) return null;
    const ok = (last_is_edge and max_run >= 4 and rule_chars >= 6) or
        (max_run >= 8 and rule_chars >= 8);
    return if (ok) .{ .left = start, .right = last } else null;
}

fn detectPromptPrefix(cells: []const Cell, inner_left: usize, inner_right: usize) ?PromptPrefix {
    const right = @min(inner_right, cells.len);
    const left = @min(inner_left, right);
    const lx = firstNonSpace(cells, left, @min(left + 3, right)) orelse return null;
    const cp = cells[lx].codepoint();
    if (!isPromptLeaderChar(cp)) return null;

    var after = lx + cells[lx].gridWidth();
    if (cp == '>') {
        var extra: usize = 0;
        while (extra < 2 and after < right and cells[after].codepoint() == '>') : (extra += 1) {
            after += 1;
        }
    }
    if (after >= right or !isBlank(cells[after])) return null;
    return .{ .leader_x = lx, .content_left = @min(after + 1, right) };
}

inline fn rowCells(pin: Pin) []const Cell {
    return pin.node.page().getCells(pin.rowAndCell().row);
}

inline fn isBlank(cell: Cell) bool {
    return cell.wide != .spacer_tail and cell.wide != .spacer_head and
        (!cell.hasText() or cell.codepoint() == ' ');
}

fn isBlankRange(cells: []const Cell, lo: usize, hi: usize) bool {
    const start = @min(lo, cells.len);
    const end = @min(hi, cells.len);
    for (cells[start..end]) |c| {
        if (!isBlank(c)) return false;
    }
    return true;
}

fn firstNonSpace(cells: []const Cell, lo: usize, hi: usize) ?usize {
    const start = @min(lo, cells.len);
    const end = @min(hi, cells.len);
    for (cells[start..end], start..) |c, x| {
        if (c.wide != .spacer_tail and c.wide != .spacer_head and !isBlank(c)) return x;
    }
    return null;
}

fn isPromptLeaderChar(cp: u21) bool {
    return switch (cp) {
        '>', '$', '%', 0x00BB, 0x03BB, 0x203A, 0x2192, 0x25B6, 0x25B8, 0x276F, 0x279C => true,
        else => false,
    };
}

fn isHorizontalRuleChar(cp: u21) bool {
    return switch (cp) {
        0x2500...0x2501, 0x2504...0x2505, 0x2508...0x2509, 0x254C...0x254D, 0x2550, 0x2581, 0x2594 => true,
        else => false,
    };
}

fn isHorizontalBorderCorner(cp: u21) bool {
    return switch (cp) {
        0x250C, 0x250F, 0x2510, 0x2513, 0x2514, 0x2517, 0x2518, 0x251B, 0x251C, 0x2523, 0x2524, 0x252B, 0x2554, 0x2557, 0x255A, 0x255D, 0x2560, 0x2563, 0x256D...0x2570 => true,
        else => false,
    };
}

fn isVerticalBorderChar(cp: u21) bool {
    return switch (cp) {
        0x2502...0x2503, 0x2551, 0x258C...0x258F => true,
        else => false,
    };
}

fn isCjkCodepoint(cp: u21) bool {
    return switch (cp) {
        0x3000...0x312F, 0x31A0...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFE10...0xFE1F, 0xFE30...0xFE6B, 0xFF01...0xFF65, 0x20000...0x323AF => true,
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

fn pinAt(s: *Screen, x: usize, y: usize) Pin {
    return s.pages.pin(.{ .active = .{ .x = @intCast(x), .y = @intCast(y) } }).?;
}

test "cursor_click: same row CJK and spacer_tail normalization" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{ .cols = 30, .rows = 5, .max_scrollback_bytes = 0 });
    defer s.deinit();

    // "> 你好世界" -> cols: '>'=0, ' '=1, 你=2..3, 好=4..5, 世=6..7, 界=8..9
    try writeRowAt(&s, 0, "> 你好世界");
    setCursorAt(&s, 8, 0);

    try testing.expectEqual(Move{ .left = 3 }, resolve(&s, pinAt(&s, 3, 0))); // 你 spacer_tail
    try testing.expectEqual(Move.zero, resolve(&s, pinAt(&s, 9, 0))); // 界 spacer_tail
    try testing.expectEqual(Move{ .left = 3 }, resolve(&s, pinAt(&s, 0, 0))); // '>' gutter
    try testing.expectEqual(Move{ .right = 1 }, resolve(&s, pinAt(&s, 25, 0))); // past EOL

    // Space-padded TUI row at EOL -> zero stray moves.
    try writeRowAt(&s, 0, "> 你好世界                ");
    setCursorAt(&s, 10, 0);
    try testing.expectEqual(Move.zero, resolve(&s, pinAt(&s, 25, 0)));
}

test "cursor_click: agy wrapped 3-row CJK input moves accurately up and down" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{ .cols = 20, .rows = 8, .max_scrollback_bytes = 0 });
    defer s.deinit();

    try writeRowAt(&s, 0, "Tip: Use /diff");
    try writeRowAt(&s, 1, "────────────────────");
    try writeRowAt(&s, 2, "> 一二三四五六七八");
    try writeRowAt(&s, 3, "  甲乙丙丁戊己庚辛");
    try writeRowAt(&s, 4, "  天地玄黄");
    try writeRowAt(&s, 5, "────────── ctx 78% ─");
    try writeRowAt(&s, 6, "esc to cancel");
    try testing.expect(!pinAt(&s, 0, 2).rowAndCell().row.wrap);

    // Cursor on 黄 (index 19).
    setCursorAt(&s, 8, 4);
    try testing.expectEqual(Move{ .left = 19 }, resolve(&s, pinAt(&s, 2, 2))); // 一
    try testing.expectEqual(Move{ .left = 12 }, resolve(&s, pinAt(&s, 17, 2))); // 八 spacer_tail
    try testing.expectEqual(Move{ .left = 9 }, resolve(&s, pinAt(&s, 6, 3))); // 丙

    // Move down from 一 (index 0) to 黄 (19) and past EOL (20).
    setCursorAt(&s, 2, 2);
    try testing.expectEqual(Move{ .right = 19 }, resolve(&s, pinAt(&s, 8, 4)));
    try testing.expectEqual(Move{ .right = 20 }, resolve(&s, pinAt(&s, 18, 4)));

    // Reject output above rule, both rules, and status footer.
    setCursorAt(&s, 8, 4);
    try testing.expectEqual(Move.zero, resolve(&s, pinAt(&s, 4, 0)));
    try testing.expectEqual(Move.zero, resolve(&s, pinAt(&s, 5, 1)));
    try testing.expectEqual(Move.zero, resolve(&s, pinAt(&s, 12, 5)));
    try testing.expectEqual(Move.zero, resolve(&s, pinAt(&s, 4, 6)));
}

test "cursor_click: TUI explicit hard newlines including blank middle row" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{ .cols = 40, .rows = 8, .max_scrollback_bytes = 0 });
    defer s.deinit();

    // Buffer: "abc\n\ndef" (a=0 b=1 c=2 \n=3 \n=4 d=5 e=6 f=7)
    try writeRowAt(&s, 0, "────────────────────────────────────────");
    try writeRowAt(&s, 1, "> abc");
    try writeRowAt(&s, 2, "  ");
    try writeRowAt(&s, 3, "  def");
    try writeRowAt(&s, 4, "────────────────────────────────────────");

    setCursorAt(&s, 3, 3); // 'e' (6)
    try testing.expectEqual(Move{ .left = 5 }, resolve(&s, pinAt(&s, 3, 1))); // 'b' (1)
    try testing.expectEqual(Move{ .left = 3 }, resolve(&s, pinAt(&s, 20, 1))); // EOL row 1 (3)

    setCursorAt(&s, 2, 1); // 'a' (0) -> blank row 2 (4)
    try testing.expectEqual(Move{ .right = 4 }, resolve(&s, pinAt(&s, 5, 2)));
}

test "cursor_click: English word-wrap vs continuous URL wrap" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{ .cols = 22, .rows = 10, .max_scrollback_bytes = 0 });
    defer s.deinit();

    // Word-wrap ending on exact right margin -> elided space (+1).
    try writeRowAt(&s, 0, "──────────────────────");
    try writeRowAt(&s, 1, "> fox jumps the across");
    try writeRowAt(&s, 2, "  meadow");
    try writeRowAt(&s, 3, "──────────────────────");
    setCursorAt(&s, 2, 2);
    try testing.expectEqual(Move{ .left = 2 }, resolve(&s, pinAt(&s, 21, 1)));

    // Continuous URL without spaces -> soft wrap (0).
    try writeRowAt(&s, 5, "──────────────────────");
    try writeRowAt(&s, 6, "> https://example.com/");
    try writeRowAt(&s, 7, "  abcdef");
    try writeRowAt(&s, 8, "──────────────────────");
    setCursorAt(&s, 2, 7);
    try testing.expectEqual(Move{ .left = 1 }, resolve(&s, pinAt(&s, 21, 6)));
}

test "cursor_click: bordered box (Gemini CLI / Ink style)" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{ .cols = 24, .rows = 6, .max_scrollback_bytes = 0 });
    defer s.deinit();

    try writeRowAt(&s, 0, "╭──────────────────────╮");
    try writeRowAt(&s, 1, "│ > 你好世界一二三四五 │");
    try writeRowAt(&s, 2, "│   六七八             │");
    try writeRowAt(&s, 3, "╰──────────────────────╯");

    setCursorAt(&s, 8, 2); // 八 (index 11)
    try testing.expectEqual(Move{ .left = 11 }, resolve(&s, pinAt(&s, 4, 1)));
    try testing.expectEqual(Move.zero, resolve(&s, pinAt(&s, 0, 1)));
    try testing.expectEqual(Move.zero, resolve(&s, pinAt(&s, 23, 1)));
}

test "cursor_click: terminal auto-wrap chain without OSC 133" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{ .cols = 12, .rows = 5, .max_scrollback_bytes = 0 });
    defer s.deinit();

    setCursorAt(&s, 0, 0);
    try s.testWriteString("$ 你好世界一二三四");
    try testing.expect(pinAt(&s, 0, 0).rowAndCell().row.wrap);
    try testing.expectEqual(Move{ .left = 8 }, resolve(&s, pinAt(&s, 2, 0)));
}

test "cursor_click: rejects crossing sibling prompts or empty space below unbordered prompt" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{ .cols = 30, .rows = 6, .max_scrollback_bytes = 0 });
    defer s.deinit();

    try writeRowAt(&s, 0, "$ ls -la");
    try writeRowAt(&s, 1, "$ echo hello");
    setCursorAt(&s, 12, 1);

    try testing.expectEqual(Move.zero, resolve(&s, pinAt(&s, 3, 0)));
    try testing.expectEqual(Move.zero, resolve(&s, pinAt(&s, 5, 3)));
}

test "cursor_click: markdown blockquote on continuation row stays inside prompt block" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{ .cols = 40, .rows = 6, .max_scrollback_bytes = 0 });
    defer s.deinit();

    try writeRowAt(&s, 0, "────────────────────────────────────────");
    try writeRowAt(&s, 1, "> note:");
    try writeRowAt(&s, 2, "  > quoted");
    try writeRowAt(&s, 3, "  done");
    try writeRowAt(&s, 4, "────────────────────────────────────────");

    setCursorAt(&s, 3, 3); // 'o' in "done" (index 16)
    try testing.expectEqual(Move{ .left = 16 }, resolve(&s, pinAt(&s, 2, 1)));
}

test "cursor_click: 80-col agy screenshot layout (38+38+15 CJK with 1-col odd margin)" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{ .cols = 79, .rows = 8, .max_scrollback_bytes = 0 });
    defer s.deinit();

    try writeRowAt(&s, 0, "Tip: Use /diff to view uncommitted changes in your workspace.");
    try writeRowAt(&s, 1, "───────────────────────────────────────────────────────────────────────────────");
    try writeRowAt(&s, 2, "> 一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十一二三四五六七八");
    try writeRowAt(&s, 3, "  甲乙丙丁戊己庚辛壬癸甲乙丙丁戊己庚辛壬癸甲乙丙丁戊己庚辛壬癸甲乙丙丁戊己庚辛");
    try writeRowAt(&s, 4, "  天地玄黄宇宙洪荒日月盈昃辰宿了");
    try writeRowAt(&s, 5, "────────────────────────────────────────────────────────────────── ctx 78% ──");
    try writeRowAt(&s, 6, "esc to cancel                                     auto · Gemini Neon · xhigh");

    setCursorAt(&s, 30, 4); // 了 (index 90)
    try testing.expectEqual(Move{ .left = 90 }, resolve(&s, pinAt(&s, 2, 2)));
    try testing.expectEqual(Move{ .left = 15 }, resolve(&s, pinAt(&s, 76, 3)));

    setCursorAt(&s, 32, 4); // EOF (index 91)
    try testing.expectEqual(Move{ .left = 16 }, resolve(&s, pinAt(&s, 76, 3)));
    try testing.expectEqual(Move.zero, resolve(&s, pinAt(&s, 50, 6)));
}

test "cursor_click: enclosed unindented TUI wrap and scrolled agy viewport" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{ .cols = 20, .rows = 10, .max_scrollback_bytes = 0 });
    defer s.deinit();

    try writeRowAt(&s, 0, "────────────────────");
    try writeRowAt(&s, 1, "❯ 一二三四五六七八九");
    try writeRowAt(&s, 2, "甲乙丙");
    try writeRowAt(&s, 3, "────────────────────");
    setCursorAt(&s, 4, 2);
    try testing.expectEqual(Move{ .left = 11 }, resolve(&s, pinAt(&s, 2, 1)));

    try writeRowAt(&s, 5, "────────────────────");
    try writeRowAt(&s, 6, "  一二三四五六七八九");
    try writeRowAt(&s, 7, "  甲乙丙");
    try writeRowAt(&s, 8, "────────── ctx 78% ─");
    setCursorAt(&s, 6, 7);
    try testing.expectEqual(Move{ .left = 11 }, resolve(&s, pinAt(&s, 2, 6)));
}

test "cursor_click: mixed ASCII+CJK odd-column wrap and code-indented newline" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{ .cols = 20, .rows = 10, .max_scrollback_bytes = 0 });
    defer s.deinit();

    try writeRowAt(&s, 0, "────────────────────");
    try writeRowAt(&s, 1, "> abc一二三四五六七");
    try writeRowAt(&s, 2, "  甲乙");
    try writeRowAt(&s, 3, "────────────────────");
    setCursorAt(&s, 4, 2);
    try testing.expectEqual(Move{ .left = 11 }, resolve(&s, pinAt(&s, 2, 1)));

    try writeRowAt(&s, 5, "────────────────────");
    try writeRowAt(&s, 6, "> def f():");
    try writeRowAt(&s, 7, "      x");
    try writeRowAt(&s, 8, "────────────────────");
    setCursorAt(&s, 6, 7);
    try testing.expectEqual(Move{ .left = 13 }, resolve(&s, pinAt(&s, 2, 6)));
}

test "cursor_click: same-row continuation gutter clamps and mixed soft+hard wrap" {
    const testing = std.testing;
    var s = try Screen.init(testing.io, testing.allocator, .{ .cols = 20, .rows = 8, .max_scrollback_bytes = 0 });
    defer s.deinit();

    try writeRowAt(&s, 0, "────────────────────");
    try writeRowAt(&s, 1, "> 一二三四五六七八");
    try writeRowAt(&s, 2, "  甲乙");
    try writeRowAt(&s, 3, "  天地");
    try writeRowAt(&s, 4, "────────── ctx 78% ─");

    setCursorAt(&s, 4, 3); // 地
    try testing.expectEqual(Move{ .left = 1 }, resolve(&s, pinAt(&s, 0, 3)));
    try testing.expectEqual(Move{ .left = 12 }, resolve(&s, pinAt(&s, 2, 1)));
}
