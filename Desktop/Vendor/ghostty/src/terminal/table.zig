const std = @import("std");
const formatter = @import("formatter.zig");
const pagepkg = @import("page.zig");
const point = @import("point.zig");
const PageList = @import("PageList.zig");
const Screen = @import("Screen.zig");
const Selection = @import("Selection.zig");
const size = @import("size.zig");

const Allocator = std.mem.Allocator;

const Family = enum { ascii, unicode };

pub const TableFormat = enum(c_int) {
    markdown = 0,
    tsv = 1,
};

const max_table_cols = 64;
const max_scan_radius = 256;
const max_window_rows = max_scan_radius * 2 + 1;

/// Stack-allocated bounded row window around an anchor pin, spanning into
/// scrollback above and buffer rows below the current viewport with O(1) cell
/// lookups per row.
const RowWindow = struct {
    cols: size.CellCountInt,
    pins: [max_window_rows]PageList.Pin = undefined,
    count: usize = 0,
    anchor: usize = 0,

    fn initFromViewport(pages: *const PageList, coord: point.Coordinate) ?RowWindow {
        if (coord.x >= pages.cols or coord.y >= pages.rows) return null;
        const anchor_pin = pages.pin(.{ .viewport = .{
            .x = 0,
            .y = coord.y,
        } }) orelse return null;
        return initFromPin(pages, anchor_pin);
    }

    fn initFromPin(pages: *const PageList, pin: PageList.Pin) RowWindow {
        var anchor_pin = pin;
        anchor_pin.x = 0;

        var above: [max_scan_radius]PageList.Pin = undefined;
        var above_count: usize = 0;
        var cur = anchor_pin;
        while (above_count < max_scan_radius) {
            const prev = cur.up(1) orelse break;
            above[above_count] = prev;
            above_count += 1;
            cur = prev;
        }

        var win: RowWindow = .{
            .cols = pages.cols,
            .count = 0,
            .anchor = above_count,
        };

        var i = above_count;
        while (i > 0) {
            i -= 1;
            win.pins[win.count] = above[i];
            win.count += 1;
        }

        win.pins[win.count] = anchor_pin;
        win.count += 1;

        cur = anchor_pin;
        var below_count: usize = 0;
        while (below_count < max_scan_radius) {
            const next = cur.down(1) orelse break;
            win.pins[win.count] = next;
            win.count += 1;
            below_count += 1;
            cur = next;
        }

        return win;
    }

    fn pinAt(self: *const RowWindow, x: size.CellCountInt, row: usize) ?PageList.Pin {
        if (row >= self.count) return null;
        var p = self.pins[row];
        if (x >= p.node.cols()) return null;
        p.x = x;
        return p;
    }

    fn cellAt(self: *const RowWindow, x: size.CellCountInt, row: usize) ?*const pagepkg.Cell {
        if (row >= self.count) return null;
        const p = self.pins[row];
        if (x >= p.node.cols()) return null;
        return p.node.page().getRowAndCell(x, p.y).cell;
    }
};

const ColRange = struct {
    left: size.CellCountInt,
    right: size.CellCountInt,
};

const RowBand = struct {
    top: usize,
    bottom: usize,
};

const BorderlessSep = struct {
    left: size.CellCountInt,
    right: size.CellCountInt,
    family: Family,
    has_left_border: bool,
    has_right_border: bool,
    inner_seps: [max_table_cols]size.CellCountInt = undefined,
    inner_sep_count: usize = 0,
};

const TableGeometry = struct {
    /// Inclusive visual bounding box of the entire table within `RowWindow`.
    left: size.CellCountInt,
    right: size.CellCountInt,
    top: usize,
    bottom: usize,
    family: Family,
    is_bordered: bool,
    cols: [max_table_cols]ColRange = undefined,
    col_count: usize = 0,
    /// Bordered-only separator span (when `is_bordered == true`).
    span: Span = .{ .left = 0, .right = 0, .family = .unicode },
    /// Borderless-only separator metadata (when `is_bordered == false`).
    borderless_sep: BorderlessSep = .{
        .left = 0,
        .right = 0,
        .family = .unicode,
        .has_left_border = false,
        .has_right_border = false,
    },
    /// First horizontal separator row inside a borderless table (splits header from body).
    first_sep_y: usize = 0,
};

const Glyph = struct {
    left: bool = false,
    right: bool = false,
    up: bool = false,
    down: bool = false,
    family: ?Family = null,

    fn horizontal(self: Glyph) bool {
        return self.left or self.right;
    }

    fn vertical(self: Glyph) bool {
        return self.up or self.down;
    }
};

const Span = struct {
    left: size.CellCountInt,
    right: size.CellCountInt,
    family: Family,
};

pub fn hasTableAt(screen: *const Screen, coord: point.Coordinate) bool {
    const win = RowWindow.initFromViewport(&screen.pages, coord) orelse return false;
    return findTable(&win, coord.x, win.anchor) != null;
}

pub fn extractCell(
    alloc: Allocator,
    screen: *const Screen,
    coord: point.Coordinate,
) Allocator.Error!?[:0]const u8 {
    const win = RowWindow.initFromViewport(&screen.pages, coord) orelse return null;
    const cell_bounds = findCellBounds(&win, coord.x, win.anchor) orelse return null;

    const top_left = win.pinAt(cell_bounds.left, cell_bounds.top) orelse return null;
    const bottom_right = win.pinAt(cell_bounds.right, cell_bounds.bottom) orelse return null;

    var sel = Selection.init(top_left, bottom_right, true);
    sel.table_cell = true;

    const text = try formatSelection(alloc, screen, sel, null);
    if (text.len == 0) {
        alloc.free(text);
        return null;
    }
    return text;
}

pub fn formatSelection(
    alloc: Allocator,
    screen: *const Screen,
    sel: Selection,
    codepoint_map: ?std.MultiArrayList(formatter.CodepointMap),
) Allocator.Error![:0]const u8 {
    var raw: std.Io.Writer.Allocating = .init(alloc);
    defer raw.deinit();

    var fmt: formatter.PageListFormatter = .init(&screen.pages, .{
        .emit = .plain,
        .unwrap = false,
        .trim = false,
        .codepoint_map = codepoint_map,
    });
    fmt.top_left = sel.topLeft(screen);
    fmt.bottom_right = sel.bottomRight(screen);
    fmt.rectangle = true;
    fmt.format(&raw.writer) catch return error.OutOfMemory;

    return try formatCellText(alloc, raw.written());
}

pub fn selectCell(screen: *const Screen, coord: point.Coordinate) ?Selection {
    const win = RowWindow.initFromViewport(&screen.pages, coord) orelse return null;
    const cell_bounds = findCellBounds(&win, coord.x, win.anchor) orelse return null;
    if (!cellBoundsHasText(&win, cell_bounds)) return null;

    const top_left = win.pinAt(cell_bounds.left, cell_bounds.top) orelse return null;
    const bottom_right = win.pinAt(cell_bounds.right, cell_bounds.bottom) orelse return null;

    var sel = Selection.init(top_left, bottom_right, true);
    sel.table_cell = true;
    return sel;
}

/// Select the full enclosing terminal table (bordered or borderless/inner-ruled)
/// at `coord`. Sets `sel.table_block = true` so copying formats a clean Markdown table.
pub fn selectTable(screen: *const Screen, coord: point.Coordinate) ?Selection {
    const win = RowWindow.initFromViewport(&screen.pages, coord) orelse return null;
    const tbl = findTable(&win, coord.x, win.anchor) orelse return null;

    const top_left = win.pinAt(tbl.left, tbl.top) orelse return null;
    const bottom_right = win.pinAt(tbl.right, tbl.bottom) orelse return null;

    var sel = Selection.init(top_left, bottom_right, true);
    sel.table_block = true;
    return sel;
}

/// Extract the full enclosing terminal table at `coord` formatted as Markdown or TSV.
pub fn extractTable(
    alloc: Allocator,
    screen: *const Screen,
    coord: point.Coordinate,
    format: TableFormat,
    codepoint_map: ?std.MultiArrayList(formatter.CodepointMap),
) Allocator.Error!?[:0]const u8 {
    const win = RowWindow.initFromViewport(&screen.pages, coord) orelse return null;
    const tbl = findTable(&win, coord.x, win.anchor) orelse return null;
    return try formatTableGeometry(alloc, screen, &win, &tbl, format, codepoint_map);
}

/// Format a `table_block` selection as Markdown or TSV. If the underlying table
/// is no longer present at the selection's location, falls back cleanly to raw
/// rectangular plain-text formatting.
pub fn formatTableSelection(
    alloc: Allocator,
    screen: *const Screen,
    sel: Selection,
    format: TableFormat,
    codepoint_map: ?std.MultiArrayList(formatter.CodepointMap),
) Allocator.Error![:0]const u8 {
    const tl = sel.topLeft(screen);
    const win = RowWindow.initFromPin(&screen.pages, tl);
    if (findTable(&win, tl.x, win.anchor)) |tbl| {
        if (try formatTableGeometry(alloc, screen, &win, &tbl, format, codepoint_map)) |formatted| {
            return formatted;
        }
    }

    var raw: std.Io.Writer.Allocating = .init(alloc);
    defer raw.deinit();
    var fmt: formatter.PageListFormatter = .init(&screen.pages, .{
        .emit = .plain,
        .unwrap = false,
        .trim = true,
        .codepoint_map = codepoint_map,
    });
    fmt.top_left = tl;
    fmt.bottom_right = sel.bottomRight(screen);
    fmt.rectangle = sel.rectangle;
    fmt.format(&raw.writer) catch return error.OutOfMemory;
    return try raw.toOwnedSliceSentinel(0);
}

fn formatTableGeometry(
    alloc: Allocator,
    screen: *const Screen,
    win: *const RowWindow,
    tbl: *const TableGeometry,
    format: TableFormat,
    codepoint_map: ?std.MultiArrayList(formatter.CodepointMap),
) Allocator.Error!?[:0]const u8 {
    var rows: std.ArrayListUnmanaged(RowBand) = .empty;
    defer rows.deinit(alloc);
    try collectLogicalRows(alloc, win, tbl, &rows);
    if (rows.items.len == 0 or tbl.col_count < 2) return null;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    for (rows.items, 0..) |band, row_idx| {
        switch (format) {
            .markdown => {
                if (row_idx > 0) out.writer.writeByte('\n') catch return error.OutOfMemory;
                out.writer.writeAll("|") catch return error.OutOfMemory;
                for (0..tbl.col_count) |col_idx| {
                    const col = tbl.cols[col_idx];
                    const cell_text = try extractCellRect(
                        alloc,
                        screen,
                        win,
                        col.left,
                        col.right,
                        band.top,
                        band.bottom,
                        codepoint_map,
                    );
                    defer alloc.free(cell_text);
                    out.writer.writeByte(' ') catch return error.OutOfMemory;
                    try writeMarkdownCell(&out.writer, cell_text);
                    out.writer.writeAll(" |") catch return error.OutOfMemory;
                }
                if (row_idx == 0) {
                    out.writer.writeByte('\n') catch return error.OutOfMemory;
                    out.writer.writeAll("|") catch return error.OutOfMemory;
                    for (0..tbl.col_count) |_| {
                        out.writer.writeAll(" --- |") catch return error.OutOfMemory;
                    }
                }
            },
            .tsv => {
                if (row_idx > 0) out.writer.writeByte('\n') catch return error.OutOfMemory;
                for (0..tbl.col_count) |col_idx| {
                    if (col_idx > 0) out.writer.writeByte('\t') catch return error.OutOfMemory;
                    const col = tbl.cols[col_idx];
                    const cell_text = try extractCellRect(
                        alloc,
                        screen,
                        win,
                        col.left,
                        col.right,
                        band.top,
                        band.bottom,
                        codepoint_map,
                    );
                    defer alloc.free(cell_text);
                    try writeTsvCell(&out.writer, cell_text);
                }
            },
        }
    }

    if (out.written().len == 0) return null;
    return try out.toOwnedSliceSentinel(0);
}

fn extractCellRect(
    alloc: Allocator,
    screen: *const Screen,
    win: *const RowWindow,
    left: size.CellCountInt,
    right: size.CellCountInt,
    top: usize,
    bottom: usize,
    codepoint_map: ?std.MultiArrayList(formatter.CodepointMap),
) Allocator.Error![:0]const u8 {
    if (left > right or top > bottom) return try formatCellText(alloc, "");
    const tl = win.pinAt(left, top) orelse return try formatCellText(alloc, "");
    const br = win.pinAt(right, bottom) orelse return try formatCellText(alloc, "");
    var raw: std.Io.Writer.Allocating = .init(alloc);
    defer raw.deinit();
    var fmt: formatter.PageListFormatter = .init(&screen.pages, .{
        .emit = .plain,
        .unwrap = false,
        .trim = false,
        .codepoint_map = codepoint_map,
    });
    fmt.top_left = tl;
    fmt.bottom_right = br;
    fmt.rectangle = true;
    fmt.format(&raw.writer) catch return error.OutOfMemory;
    return try formatCellText(alloc, raw.written());
}

fn writeMarkdownCell(writer: anytype, text: []const u8) Allocator.Error!void {
    for (text) |ch| {
        switch (ch) {
            '|' => writer.writeAll("\\|") catch return error.OutOfMemory,
            '\n' => writer.writeAll("<br>") catch return error.OutOfMemory,
            '\r' => {},
            else => writer.writeByte(ch) catch return error.OutOfMemory,
        }
    }
}

fn writeTsvCell(writer: anytype, text: []const u8) Allocator.Error!void {
    const needs_quotes = std.mem.indexOfAny(u8, text, "\n\r\t\"") != null;
    if (!needs_quotes) {
        writer.writeAll(text) catch return error.OutOfMemory;
        return;
    }
    writer.writeByte('"') catch return error.OutOfMemory;
    for (text) |ch| {
        switch (ch) {
            '"' => writer.writeAll("\"\"") catch return error.OutOfMemory,
            '\t' => writer.writeByte(' ') catch return error.OutOfMemory,
            '\r' => {},
            else => writer.writeByte(ch) catch return error.OutOfMemory,
        }
    }
    writer.writeByte('"') catch return error.OutOfMemory;
}

/// Returns inclusive cell content bounds (`left..right`, `top..bottom`) for the
/// cell at `(x, y)` inside `win`, rejecting borders, separator rows, and
/// coordinates outside tables.
fn findCellBounds(win: *const RowWindow, x: size.CellCountInt, y: usize) ?CellBounds {
    if (x >= win.cols or y >= win.count) return null;
    const tbl = findTable(win, x, y) orelse return null;
    return findCellInTable(win, &tbl, x, y);
}

fn findTable(win: *const RowWindow, x: size.CellCountInt, y: usize) ?TableGeometry {
    if (x >= win.cols or y >= win.count) return null;
    if (findBorderedTable(win, x, y)) |tbl| return tbl;
    return findBorderlessTable(win, x, y);
}

fn findBorderedTable(win: *const RowWindow, x: size.CellCountInt, y: usize) ?TableGeometry {
    // Locate an enclosing separator span above or at `y` and below or at `y`.
    const ref_span: Span = blk: {
        if (horizontalSpan(win, x, y)) |on_row| {
            if (x >= on_row.left and x <= on_row.right) break :blk on_row;
        }
        // Handle clicks/probes directly on the left or right corner/tee of a horizontal
        // separator (where `center.left` or `center.right` is false at the outer edge).
        const g = glyphAt(win, x, y);
        if (g.right and !g.left and x + 1 < win.cols) {
            if (horizontalSpan(win, x + 1, y)) |on_row| {
                if (x >= on_row.left and x <= on_row.right) break :blk on_row;
            }
        }
        if (g.left and !g.right and x > 0) {
            if (horizontalSpan(win, x - 1, y)) |on_row| {
                if (x >= on_row.left and x <= on_row.right) break :blk on_row;
            }
        }
        // Handle clicks directly on the outer left or right vertical border (`│`/`|`)
        // by probing one cell inward.
        if (g.up and g.down and !g.horizontal()) {
            if (x + 1 < win.cols) {
                if (findSeparator(win, x + 1, y, .up)) |u| {
                    if (findSeparator(win, x + 1, y, .down)) |l| {
                        if (u.left == l.left and u.right == l.right and u.family == l.family and x >= u.left and x <= u.right) {
                            break :blk u;
                        }
                    }
                }
            }
            if (x > 0) {
                if (findSeparator(win, x - 1, y, .up)) |u| {
                    if (findSeparator(win, x - 1, y, .down)) |l| {
                        if (u.left == l.left and u.right == l.right and u.family == l.family and x >= u.left and x <= u.right) {
                            break :blk u;
                        }
                    }
                }
            }
        }
        const upper = findSeparator(win, x, y, .up) orelse return null;
        const lower = findSeparator(win, x, y, .down) orelse return null;
        if (upper.left != lower.left or
            upper.right != lower.right or
            upper.family != lower.family) return null;
        break :blk upper;
    };

    const top = findOuterBorder(win, ref_span, y, .up) orelse return null;
    const bottom = findOuterBorder(win, ref_span, y, .down) orelse return null;
    if (top >= bottom or y < top or y > bottom) return null;
    if (x < ref_span.left or x > ref_span.right) return null;

    var tbl: TableGeometry = .{
        .left = ref_span.left,
        .right = ref_span.right,
        .top = top,
        .bottom = bottom,
        .family = ref_span.family,
        .is_bordered = true,
        .span = ref_span,
    };

    var boundary_positions: [max_table_cols + 1]size.CellCountInt = undefined;
    var boundary_count: usize = 0;
    var bx = ref_span.left;
    while (bx <= ref_span.right) : (bx += 1) {
        if (isBoundary(win, ref_span, top, bx)) {
            if (boundary_count >= boundary_positions.len) return null;
            boundary_positions[boundary_count] = bx;
            boundary_count += 1;
        }
    }
    if (boundary_count < 3) return null;

    var separator_count: usize = 0;
    var row = top;
    while (row <= bottom) : (row += 1) {
        const separator = isSeparator(win, ref_span, row);
        if (separator) separator_count += 1;

        var col = ref_span.left;
        while (col <= ref_span.right) : (col += 1) {
            const boundary = isBoundary(win, ref_span, top, col);
            const glyph = glyphAt(win, col, row);

            if (separator) {
                const needs_up = row != top;
                const needs_down = row != bottom;
                if (boundary) {
                    if (connectedUp(win, col, row) != needs_up or
                        connectedDown(win, col, row) != needs_down) return null;
                } else if (glyph.vertical()) return null;
            } else if (boundary) {
                if (!glyph.up or !glyph.down or glyph.horizontal()) return null;
            }

            if ((separator or boundary) and glyph.family != ref_span.family) return null;
        }
    }
    if (separator_count < 2) return null;

    for (0..boundary_count - 1) |i| {
        const c_left = boundary_positions[i] + 1;
        const c_right = boundary_positions[i + 1] - 1;
        if (c_left > c_right) return null;
        tbl.cols[i] = .{ .left = c_left, .right = c_right };
    }
    tbl.col_count = boundary_count - 1;
    return tbl;
}

/// Detects borderless / inner-ruled Markdown-style tables (such as AGY's
/// `col1 │ col2 │ col3` with `────┼────┼────` header divider and no outer frame,
/// ASCII `---+---` / `+---+---+` / `--- | ---`, or raw pipe `|---|---|` /
/// `|:---|---:|` tables).
fn findBorderlessTable(win: *const RowWindow, x: size.CellCountInt, y: usize) ?TableGeometry {
    if (win.count < 3 or win.cols < 3) return null;

    // Search upward from `y` (inclusive) first, then downward from `y + 1`,
    // stopping as soon as we find a valid horizontal separator whose vertical
    // column-divider extent encloses `(x, y)`.
    var up_row: usize = y;
    while (true) {
        if (tryBorderlessTableFromSepRow(win, up_row, x, y)) |tbl| return tbl;
        if (up_row == 0) break;
        up_row -= 1;
    }

    var down_row: usize = y + 1;
    while (down_row < win.count) : (down_row += 1) {
        if (tryBorderlessTableFromSepRow(win, down_row, x, y)) |tbl| return tbl;
    }

    return null;
}

fn tryBorderlessTableFromSepRow(
    win: *const RowWindow,
    sep_y: usize,
    clicked_x: size.CellCountInt,
    clicked_y: usize,
) ?TableGeometry {
    // Scan left-to-right across `sep_y` for candidate borderless separator spans.
    var col: size.CellCountInt = 0;
    while (col < win.cols) {
        const g = glyphAt(win, col, sep_y);
        const is_ascii_colon_start = isColonAt(win, col, sep_y);
        if (!is_ascii_colon_start and (g.family == null or (!g.horizontal() and !g.vertical()))) {
            col += 1;
            continue;
        }
        if (parseBorderlessSeparatorAt(win, sep_y, col)) |parsed| {
            col = parsed.sep.right + 1;
            if (buildBorderlessGeometry(win, parsed.sep, sep_y, clicked_x, clicked_y)) |tbl| {
                return tbl;
            }
        } else {
            col += 1;
        }
    }
    return null;
}

fn isSpaceCell(win: *const RowWindow, x: size.CellCountInt, row: usize) bool {
    const cell = win.cellAt(x, row) orelse return false;
    return !cell.hasText() or (!cell.hasGrapheme() and cell.codepoint() == ' ');
}

fn isColonAt(win: *const RowWindow, x: size.CellCountInt, row: usize) bool {
    const cell = win.cellAt(x, row) orelse return false;
    return cell.wide == .narrow and cell.hasText() and !cell.hasGrapheme() and cell.codepoint() == ':';
}

fn isPureHorizontalRule(g: Glyph, family: Family) bool {
    return g.family == family and g.left and g.right and !g.vertical();
}

/// Returns whether a horizontal separator segment begins at or just after `x`
/// (allowing a single padding space and, for ASCII GFM tables, a leading `:`).
fn nextIsHorizontalSegment(win: *const RowWindow, row: usize, x: size.CellCountInt, family: Family) bool {
    var probe = x;
    if (probe >= win.cols) return false;
    if (isSpaceCell(win, probe, row)) {
        probe += 1;
        if (probe >= win.cols) return false;
    }
    if (family == .ascii and isColonAt(win, probe, row)) {
        probe += 1;
        if (probe >= win.cols) return false;
    }
    return isPureHorizontalRule(glyphAt(win, probe, row), family);
}

fn parseBorderlessSeparatorAt(
    win: *const RowWindow,
    row: usize,
    start_x: size.CellCountInt,
) ?struct { sep: BorderlessSep } {
    if (row == 0 or row + 1 >= win.count) return null;
    const start_glyph = glyphAt(win, start_x, row);
    const family: Family = if (isColonAt(win, start_x, row))
        .ascii
    else
        (start_glyph.family orelse return null);

    var has_left_border = false;
    var has_right_border = false;
    var x = start_x;

    // Leading character: left border (`├`/`|`/`+`), pure horizontal rule (`─`/`-`),
    // or GFM alignment colon (`:---`).
    if (start_glyph.family == family and start_glyph.up and start_glyph.down and
        (!start_glyph.left or family == .ascii))
    {
        has_left_border = true;
        x += 1;
        if (x < win.cols and isSpaceCell(win, x, row) and nextIsHorizontalSegment(win, row, x, family)) {
            x += 1;
        }
    } else if (isPureHorizontalRule(start_glyph, family)) {
        // Pure horizontal start (AGY / GFM borderless style).
    } else if (family == .ascii and isColonAt(win, start_x, row) and
        start_x + 1 < win.cols and isPureHorizontalRule(glyphAt(win, start_x + 1, row), .ascii))
    {
        // GFM left-aligned column without outer pipe (`:--- | ---`).
        x += 1;
    } else {
        return null;
    }

    var sep: BorderlessSep = .{
        .left = start_x,
        .right = start_x,
        .family = family,
        .has_left_border = has_left_border,
        .has_right_border = false,
    };

    var saw_horizontal_in_segment = false;
    var last_valid_x = start_x;

    while (x < win.cols) : (x += 1) {
        const g = glyphAt(win, x, row);

        if (isPureHorizontalRule(g, family)) {
            saw_horizontal_in_segment = true;
            last_valid_x = x;
            continue;
        }

        // GFM alignment colon (`:---`, `---:`, `:---:`) in ASCII separators.
        if (family == .ascii and isColonAt(win, x, row)) {
            if (!saw_horizontal_in_segment) {
                if (x + 1 < win.cols and isPureHorizontalRule(glyphAt(win, x + 1, row), .ascii)) {
                    continue;
                }
                break;
            }
            last_valid_x = x;
            continue;
        }

        // Allow optional padding spaces directly before a column divider (`--- | ---`, `─── │ ───`).
        if (isSpaceCell(win, x, row)) {
            if (saw_horizontal_in_segment and x + 1 < win.cols) {
                const ng = glyphAt(win, x + 1, row);
                if (ng.family == family and ng.up and ng.down) {
                    continue;
                }
            }
            break;
        }

        if (g.family != family) break;

        if (g.up and g.down) {
            if (!saw_horizontal_in_segment) return null;
            // Check whether another horizontal segment follows (inner crossing)
            // or this terminates the span as a right outer border (`┤`/`|`/`+`).
            if (x + 1 < win.cols and nextIsHorizontalSegment(win, row, x + 1, family)) {
                if (sep.inner_sep_count >= max_table_cols - 1) return null;
                sep.inner_seps[sep.inner_sep_count] = x;
                sep.inner_sep_count += 1;
                saw_horizontal_in_segment = false;
                last_valid_x = x;
                if (x + 1 < win.cols and isSpaceCell(win, x + 1, row)) {
                    x += 1;
                }
                continue;
            } else if (!g.right or family == .ascii) {
                // Right outer border (`┤` or trailing `|`/`+`).
                has_right_border = true;
                last_valid_x = x;
                break;
            } else {
                break;
            }
        }

        break;
    }

    if (!saw_horizontal_in_segment or sep.inner_sep_count == 0) return null;
    sep.right = last_valid_x;
    sep.has_right_border = has_right_border;
    if (sep.right <= sep.left + 1) return null;

    // Require aligned vertical column separators immediately above AND below `row`
    // AND real non-whitespace cell text (excluding dividers) on both sides.
    if (!isBorderlessContentRow(win, &sep, row - 1)) return null;
    if (!isBorderlessContentRow(win, &sep, row + 1)) return null;
    if (!borderlessRowHasCellText(win, &sep, row - 1)) return null;
    if (!borderlessRowHasCellText(win, &sep, row + 1)) return null;

    return .{ .sep = sep };
}

fn isBorderlessContentRow(
    win: *const RowWindow,
    sep: *const BorderlessSep,
    row: usize,
) bool {
    for (0..sep.inner_sep_count) |i| {
        const g = glyphAt(win, sep.inner_seps[i], row);
        if (g.family != sep.family or !g.up or !g.down or g.horizontal()) return false;
    }
    if (sep.has_left_border) {
        const g = glyphAt(win, sep.left, row);
        if (g.family != sep.family or !g.up or !g.down or g.horizontal()) return false;
    }
    if (sep.has_right_border) {
        const g = glyphAt(win, sep.right, row);
        if (g.family != sep.family or !g.up or !g.down or g.horizontal()) return false;
    }
    return true;
}

fn borderlessRowHasCellText(
    win: *const RowWindow,
    sep: *const BorderlessSep,
    row: usize,
) bool {
    var cur_left: size.CellCountInt = if (sep.has_left_border) sep.left + 1 else sep.left;
    for (0..sep.inner_sep_count) |i| {
        const sx = sep.inner_seps[i];
        if (sx > 0 and cur_left <= sx - 1) {
            if (rowHasNonSpaceText(win, row, cur_left, sx - 1)) return true;
        }
        cur_left = sx + 1;
    }
    const last_right: size.CellCountInt = if (sep.has_right_border)
        (if (sep.right > 0) sep.right - 1 else 0)
    else
        (if (win.cols > 0) win.cols - 1 else 0);
    if (cur_left <= last_right) {
        if (rowHasNonSpaceText(win, row, cur_left, last_right)) return true;
    }
    return false;
}

fn isMatchingBorderlessSeparator(
    win: *const RowWindow,
    sep: *const BorderlessSep,
    row: usize,
) bool {
    var x = sep.left;
    var sep_idx: usize = 0;
    var saw_horizontal_in_segment = false;
    while (x <= sep.right) : (x += 1) {
        const g = glyphAt(win, x, row);
        if (sep.has_left_border and x == sep.left) {
            if (g.family != sep.family or !g.up or !g.down) return false;
            continue;
        }
        if (sep.has_right_border and x == sep.right) {
            if (!saw_horizontal_in_segment or g.family != sep.family or !g.up or !g.down) return false;
            continue;
        }
        if (sep_idx < sep.inner_sep_count and x == sep.inner_seps[sep_idx]) {
            if (!saw_horizontal_in_segment or g.family != sep.family or !g.up or !g.down) return false;
            sep_idx += 1;
            saw_horizontal_in_segment = false;
            continue;
        }
        if (isPureHorizontalRule(g, sep.family)) {
            saw_horizontal_in_segment = true;
            continue;
        }
        if (sep.family == .ascii and isColonAt(win, x, row)) {
            continue;
        }
        if (isSpaceCell(win, x, row)) {
            continue;
        }
        return false;
    }
    return sep_idx == sep.inner_sep_count and saw_horizontal_in_segment;
}

fn buildBorderlessGeometry(
    win: *const RowWindow,
    sep: BorderlessSep,
    seed_sep_y: usize,
    clicked_x: size.CellCountInt,
    clicked_y: usize,
) ?TableGeometry {
    // Expand upward while rows remain part of the same table.
    var top: usize = seed_sep_y - 1;
    var first_sep_y: usize = seed_sep_y;
    var scan: usize = top;
    while (scan > 0) {
        const prev = scan - 1;
        if (isMatchingBorderlessSeparator(win, &sep, prev)) {
            first_sep_y = prev;
            scan = prev;
            top = prev;
        } else if (isBorderlessContentRow(win, &sep, prev)) {
            scan = prev;
            if (borderlessRowHasCellText(win, &sep, prev)) {
                top = prev;
            }
        } else {
            break;
        }
    }
    // Trim any leading separator row without a header above it.
    if (isMatchingBorderlessSeparator(win, &sep, top)) {
        if (top + 1 >= win.count) return null;
        top += 1;
    }

    // Expand downward while rows remain part of the same table.
    var bottom: usize = seed_sep_y + 1;
    var dscan: usize = bottom;
    while (dscan + 1 < win.count) {
        const next = dscan + 1;
        if (isMatchingBorderlessSeparator(win, &sep, next)) {
            dscan = next;
        } else if (isBorderlessContentRow(win, &sep, next)) {
            dscan = next;
            if (borderlessRowHasCellText(win, &sep, next)) {
                bottom = next;
            }
        } else {
            break;
        }
    }

    if (clicked_y < top or clicked_y > bottom) return null;

    // Effective right edge: if there is no right outer border, allow the rightmost
    // column to extend to the widest content cell across all table rows.
    var table_right = sep.right;
    if (!sep.has_right_border) {
        var r = top;
        while (r <= bottom) : (r += 1) {
            if (isMatchingBorderlessSeparator(win, &sep, r)) continue;
            var cx = win.cols;
            while (cx > table_right + 1) {
                cx -= 1;
                if (hasTextAt(win, cx, r)) {
                    table_right = cx;
                    break;
                }
            }
        }
    }

    if (clicked_x < sep.left or clicked_x > table_right) return null;

    var tbl: TableGeometry = .{
        .left = sep.left,
        .right = table_right,
        .top = top,
        .bottom = bottom,
        .family = sep.family,
        .is_bordered = false,
        .borderless_sep = sep,
        .first_sep_y = first_sep_y,
    };

    // Build inclusive content column ranges `[col.left, col.right]`.
    var col_idx: usize = 0;
    var cur_left: size.CellCountInt = if (sep.has_left_border) sep.left + 1 else sep.left;
    for (0..sep.inner_sep_count) |i| {
        const sx = sep.inner_seps[i];
        if (sx == 0 or cur_left > sx - 1) return null;
        tbl.cols[col_idx] = .{ .left = cur_left, .right = sx - 1 };
        col_idx += 1;
        cur_left = sx + 1;
    }
    const last_right: size.CellCountInt = if (sep.has_right_border) table_right - 1 else table_right;
    if (cur_left > last_right or col_idx >= max_table_cols) return null;
    tbl.cols[col_idx] = .{ .left = cur_left, .right = last_right };
    tbl.col_count = col_idx + 1;

    if (tbl.col_count < 2) return null;
    return tbl;
}

fn findCellInTable(
    win: *const RowWindow,
    tbl: *const TableGeometry,
    clicked_x: size.CellCountInt,
    clicked_y: usize,
) ?CellBounds {
    if (tbl.is_bordered) {
        if (isSeparator(win, tbl.span, clicked_y)) return null;
    } else {
        if (isMatchingBorderlessSeparator(win, &tbl.borderless_sep, clicked_y)) return null;
    }

    // Match column range (rejects clicks directly on vertical dividers).
    var col_range: ?ColRange = null;
    for (0..tbl.col_count) |i| {
        const col = tbl.cols[i];
        if (clicked_x >= col.left and clicked_x <= col.right) {
            col_range = col;
            break;
        }
    }
    const matched_col = col_range orelse return null;

    // Match logical row band containing `clicked_y`.
    if (tbl.is_bordered) {
        var sep_above: ?usize = null;
        var sep_below: ?usize = null;
        var r = tbl.top;
        while (r <= tbl.bottom) : (r += 1) {
            if (isSeparator(win, tbl.span, r)) {
                if (r < clicked_y) sep_above = r;
                if (r > clicked_y and sep_below == null) sep_below = r;
            }
        }
        const top_sep = sep_above orelse return null;
        const bot_sep = sep_below orelse return null;
        if (top_sep + 1 > bot_sep - 1) return null;
        return .{
            .left = matched_col.left,
            .right = matched_col.right,
            .top = top_sep + 1,
            .bottom = bot_sep - 1,
        };
    }

    // Borderless table: find enclosing logical row band containing `clicked_y`.
    var band_top = tbl.top;
    var band_bottom = tbl.bottom;
    var sep_count: usize = 0;
    var r = tbl.top;
    while (r <= tbl.bottom) : (r += 1) {
        if (isMatchingBorderlessSeparator(win, &tbl.borderless_sep, r)) {
            sep_count += 1;
            if (r < clicked_y) band_top = r + 1;
            if (r > clicked_y and band_bottom == tbl.bottom) band_bottom = r - 1;
        }
    }
    if (band_top > band_bottom) return null;

    // Header band (above `first_sep_y`) or body bands already separated by interior
    // horizontal rules stay intact as one logical row.
    if (clicked_y < tbl.first_sep_y or sep_count >= 2) {
        return .{
            .left = matched_col.left,
            .right = matched_col.right,
            .top = band_top,
            .bottom = band_bottom,
        };
    }

    // Single-header-separator body (e.g. AGY): resolve the logical row containing `clicked_y`.
    const logical = findBorderlessBodyLogicalRow(win, tbl, band_top, band_bottom, clicked_y) orelse return null;
    return .{
        .left = matched_col.left,
        .right = matched_col.right,
        .top = logical.top,
        .bottom = logical.bottom,
    };
}

fn collectLogicalRows(
    alloc: Allocator,
    win: *const RowWindow,
    tbl: *const TableGeometry,
    out: *std.ArrayListUnmanaged(RowBand),
) Allocator.Error!void {
    if (tbl.is_bordered) {
        var r = tbl.top;
        while (r < tbl.bottom) {
            if (isSeparator(win, tbl.span, r)) {
                var next = r + 1;
                while (next <= tbl.bottom and !isSeparator(win, tbl.span, next)) : (next += 1) {}
                if (next <= tbl.bottom and r + 1 <= next - 1) {
                    try out.append(alloc, .{ .top = r + 1, .bottom = next - 1 });
                }
                r = next;
            } else {
                r += 1;
            }
        }
        return;
    }

    // Borderless table: count horizontal separators to see if body has row rules.
    var sep_count: usize = 0;
    var r = tbl.top;
    while (r <= tbl.bottom) : (r += 1) {
        if (isMatchingBorderlessSeparator(win, &tbl.borderless_sep, r)) sep_count += 1;
    }

    // Emit contiguous non-separator bands.
    r = tbl.top;
    while (r <= tbl.bottom) {
        if (isMatchingBorderlessSeparator(win, &tbl.borderless_sep, r)) {
            r += 1;
            continue;
        }
        const band_top = r;
        while (r + 1 <= tbl.bottom and !isMatchingBorderlessSeparator(win, &tbl.borderless_sep, r + 1)) : (r += 1) {}
        const band_bottom = r;
        r += 1;

        if (band_bottom < tbl.first_sep_y or sep_count >= 2) {
            // Header band or horizontally-ruled body row.
            try out.append(alloc, .{ .top = band_top, .bottom = band_bottom });
        } else {
            try splitBorderlessBodyBand(alloc, win, tbl, band_top, band_bottom, out);
        }
    }
}

fn splitBorderlessBodyBand(
    alloc: Allocator,
    win: *const RowWindow,
    tbl: *const TableGeometry,
    band_top: usize,
    band_bottom: usize,
    out: *std.ArrayListUnmanaged(RowBand),
) Allocator.Error!void {
    if (band_top > band_bottom) return;

    // 1. If the band contains blank interior rows, split logical rows at those gaps.
    var has_blank_gap = false;
    var r = band_top;
    while (r <= band_bottom) : (r += 1) {
        if (!tableRowHasAnyText(win, tbl, r)) {
            has_blank_gap = true;
            break;
        }
    }
    if (has_blank_gap) {
        var cur: ?usize = null;
        r = band_top;
        while (r <= band_bottom) : (r += 1) {
            if (tableRowHasAnyText(win, tbl, r)) {
                if (cur == null) cur = r;
            } else if (cur) |start| {
                try out.append(alloc, .{ .top = start, .bottom = r - 1 });
                cur = null;
            }
        }
        if (cur) |start| {
            try out.append(alloc, .{ .top = start, .bottom = band_bottom });
        }
        return;
    }

    // 2. Compact AGY-style body: merge continuation lines where either column 0
    // is blank (right columns wrapped) or all right columns are blank while the
    // current logical row already has right-column text (column 0 wrapped across
    // 2+ lines).
    var cur_top = band_top;
    var cur_row_has_other = rowOtherColsHaveText(win, tbl, band_top);
    r = band_top + 1;
    while (r <= band_bottom) : (r += 1) {
        const col0 = colHasText(win, tbl.cols[0], r);
        const other = rowOtherColsHaveText(win, tbl, r);
        const is_continuation = (!col0 and other) or (col0 and !other and cur_row_has_other);
        if (!is_continuation) {
            try out.append(alloc, .{ .top = cur_top, .bottom = r - 1 });
            cur_top = r;
            cur_row_has_other = other;
        } else {
            cur_row_has_other = cur_row_has_other or other;
        }
    }
    try out.append(alloc, .{ .top = cur_top, .bottom = band_bottom });
}

fn findBorderlessBodyLogicalRow(
    win: *const RowWindow,
    tbl: *const TableGeometry,
    band_top: usize,
    band_bottom: usize,
    target_y: usize,
) ?RowBand {
    if (target_y < band_top or target_y > band_bottom) return null;

    var has_blank_gap = false;
    var r = band_top;
    while (r <= band_bottom) : (r += 1) {
        if (!tableRowHasAnyText(win, tbl, r)) {
            has_blank_gap = true;
            break;
        }
    }
    if (has_blank_gap) {
        if (!tableRowHasAnyText(win, tbl, target_y)) return null;
        var top = target_y;
        while (top > band_top and tableRowHasAnyText(win, tbl, top - 1)) : (top -= 1) {}
        var bottom = target_y;
        while (bottom < band_bottom and tableRowHasAnyText(win, tbl, bottom + 1)) : (bottom += 1) {}
        return .{ .top = top, .bottom = bottom };
    }

    var cur_top = band_top;
    var cur_row_has_other = rowOtherColsHaveText(win, tbl, band_top);
    r = band_top + 1;
    while (r <= band_bottom) : (r += 1) {
        const col0 = colHasText(win, tbl.cols[0], r);
        const other = rowOtherColsHaveText(win, tbl, r);
        const is_continuation = (!col0 and other) or (col0 and !other and cur_row_has_other);
        if (!is_continuation) {
            if (target_y >= cur_top and target_y <= r - 1) {
                return .{ .top = cur_top, .bottom = r - 1 };
            }
            cur_top = r;
            cur_row_has_other = other;
        } else {
            cur_row_has_other = cur_row_has_other or other;
        }
    }
    if (target_y >= cur_top and target_y <= band_bottom) {
        return .{ .top = cur_top, .bottom = band_bottom };
    }
    return null;
}

fn colHasText(win: *const RowWindow, col: ColRange, y: usize) bool {
    return rowHasNonSpaceText(win, y, col.left, col.right);
}

fn rowOtherColsHaveText(win: *const RowWindow, tbl: *const TableGeometry, y: usize) bool {
    for (1..tbl.col_count) |i| {
        if (colHasText(win, tbl.cols[i], y)) return true;
    }
    return false;
}

fn tableRowHasAnyText(win: *const RowWindow, tbl: *const TableGeometry, y: usize) bool {
    for (0..tbl.col_count) |i| {
        if (colHasText(win, tbl.cols[i], y)) return true;
    }
    return false;
}

fn cellBoundsHasText(win: *const RowWindow, bounds: CellBounds) bool {
    var r = bounds.top;
    while (r <= bounds.bottom) : (r += 1) {
        if (rowHasNonSpaceText(win, r, bounds.left, bounds.right)) return true;
    }
    return false;
}

fn rowHasNonSpaceText(
    win: *const RowWindow,
    y: usize,
    left: size.CellCountInt,
    right: size.CellCountInt,
) bool {
    var x = left;
    while (x <= right and x < win.cols) : (x += 1) {
        if (hasTextAt(win, x, y)) return true;
    }
    return false;
}

fn hasTextAt(win: *const RowWindow, x: size.CellCountInt, y: usize) bool {
    const cell = win.cellAt(x, y) orelse return false;
    if (cell.hasText() and (cell.hasGrapheme() or cell.codepoint() != ' ')) return true;
    if (cell.wide != .spacer_tail or x == 0) return false;

    const head = win.cellAt(x - 1, y) orelse return false;
    return head.hasText() and
        (head.hasGrapheme() or head.codepoint() != ' ');
}

const Direction = enum { up, down };

fn findSeparator(
    win: *const RowWindow,
    x: size.CellCountInt,
    y: usize,
    direction: Direction,
) ?Span {
    var row = y;
    while (true) {
        row = switch (direction) {
            .up => if (row == 0) return null else row - 1,
            .down => if (row + 1 >= win.count) return null else row + 1,
        };

        const span = horizontalSpan(win, x, row) orelse continue;
        if (span.left < x and x < span.right) return span;
    }
}

fn findOuterBorder(
    win: *const RowWindow,
    span: Span,
    y: usize,
    direction: Direction,
) ?usize {
    var row = y;
    while (true) {
        const current = horizontalSpan(win, span.left + 1, row);
        if (current) |candidate| {
            if (candidate.left == span.left and
                candidate.right == span.right and
                candidate.family == span.family)
            {
                const outer = switch (direction) {
                    .up => connectedDown(win, span.left, row) and
                        connectedDown(win, span.right, row) and
                        !connectedUp(win, span.left, row) and
                        !connectedUp(win, span.right, row),
                    .down => connectedUp(win, span.left, row) and
                        connectedUp(win, span.right, row) and
                        !connectedDown(win, span.left, row) and
                        !connectedDown(win, span.right, row),
                };
                if (outer) return row;
            }
        }

        row = switch (direction) {
            .up => if (row == 0) return null else row - 1,
            .down => if (row + 1 >= win.count) return null else row + 1,
        };
    }
}

const CellBounds = struct {
    left: size.CellCountInt,
    right: size.CellCountInt,
    top: usize,
    bottom: usize,
};

fn isBoundary(
    win: *const RowWindow,
    span: Span,
    top: usize,
    x: size.CellCountInt,
) bool {
    const glyph = glyphAt(win, x, top);
    return glyph.family == span.family and connectedDown(win, x, top);
}

fn isSeparator(
    win: *const RowWindow,
    span: Span,
    y: usize,
) bool {
    const candidate = horizontalSpan(win, span.left + 1, y) orelse return false;
    if (candidate.left != span.left or
        candidate.right != span.right or
        candidate.family != span.family) return false;

    var x = span.left;
    while (x <= span.right) : (x += 1) {
        if (connectedLeft(win, x, y) != (x != span.left) or
            connectedRight(win, x, y) != (x != span.right)) return false;
    }
    return true;
}

fn connectedLeft(
    win: *const RowWindow,
    x: size.CellCountInt,
    y: usize,
) bool {
    if (x == 0) return false;
    return glyphAt(win, x, y).left and glyphAt(win, x - 1, y).right;
}

fn connectedRight(
    win: *const RowWindow,
    x: size.CellCountInt,
    y: usize,
) bool {
    if (x + 1 >= win.cols) return false;
    return glyphAt(win, x, y).right and glyphAt(win, x + 1, y).left;
}

fn connectedUp(
    win: *const RowWindow,
    x: size.CellCountInt,
    y: usize,
) bool {
    if (y == 0) return false;
    return glyphAt(win, x, y).up and glyphAt(win, x, y - 1).down;
}

fn connectedDown(
    win: *const RowWindow,
    x: size.CellCountInt,
    y: usize,
) bool {
    if (y + 1 >= win.count) return false;
    return glyphAt(win, x, y).down and glyphAt(win, x, y + 1).up;
}

fn horizontalSpan(
    win: *const RowWindow,
    x: size.CellCountInt,
    y: usize,
) ?Span {
    var center = glyphAt(win, x, y);
    if (!center.left or !center.right) return null;
    const family = center.family orelse return null;

    var left = x;
    while (left > 0 and center.left) {
        const next = glyphAt(win, left - 1, y);
        if (!next.right or next.family != family) break;
        left -= 1;
        center = next;
    }

    center = glyphAt(win, x, y);
    var right = x;
    while (right + 1 < win.cols and center.right) {
        const next = glyphAt(win, right + 1, y);
        if (!next.left or next.family != family) break;
        right += 1;
        center = next;
    }

    if (left == right) return null;
    return .{ .left = left, .right = right, .family = family };
}

fn glyphAt(
    win: *const RowWindow,
    x: size.CellCountInt,
    y: usize,
) Glyph {
    const cell = win.cellAt(x, y) orelse return .{};
    if (cell.wide != .narrow or !cell.hasText() or cell.hasGrapheme()) return .{};
    return classifyGlyph(cell.codepoint());
}

fn classifyGlyph(cp: u21) Glyph {
    return switch (cp) {
        '+' => .{ .left = true, .right = true, .up = true, .down = true, .family = .ascii },
        '-' => .{ .left = true, .right = true, .family = .ascii },
        '|' => .{ .up = true, .down = true, .family = .ascii },

        0x2500,
        0x2501,
        0x2504,
        0x2505,
        0x2508,
        0x2509,
        0x254C...0x254F,
        0x2550,
        => .{ .left = true, .right = true, .family = .unicode },
        0x2502,
        0x2503,
        0x2506,
        0x2507,
        0x250A,
        0x250B,
        0x2551,
        => .{ .up = true, .down = true, .family = .unicode },
        0x250C...0x250F,
        0x2552...0x2554,
        0x256D,
        => .{ .right = true, .down = true, .family = .unicode },
        0x2510...0x2513,
        0x2555...0x2557,
        0x256E,
        => .{ .left = true, .down = true, .family = .unicode },
        0x2514...0x2517,
        0x2558...0x255A,
        0x2570,
        => .{ .right = true, .up = true, .family = .unicode },
        0x2518...0x251B,
        0x255B...0x255D,
        0x256F,
        => .{ .left = true, .up = true, .family = .unicode },
        0x251C...0x2523,
        0x255E...0x2560,
        => .{ .right = true, .up = true, .down = true, .family = .unicode },
        0x2524...0x252B,
        0x2561...0x2563,
        => .{ .left = true, .up = true, .down = true, .family = .unicode },
        0x252C...0x2533,
        0x2564...0x2566,
        => .{ .left = true, .right = true, .down = true, .family = .unicode },
        0x2534...0x253B,
        0x2567...0x2569,
        => .{ .left = true, .right = true, .up = true, .family = .unicode },
        0x253C...0x254B,
        0x256A...0x256C,
        => .{ .left = true, .right = true, .up = true, .down = true, .family = .unicode },
        else => .{},
    };
}

fn formatCellText(alloc: Allocator, raw: []const u8) Allocator.Error![:0]const u8 {
    var result: std.Io.Writer.Allocating = .init(alloc);
    defer result.deinit();

    var prev_line: ?[]const u8 = null;
    var pending_blank = false;

    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0) {
            if (prev_line != null) pending_blank = true;
            continue;
        }

        if (prev_line) |prev| {
            if (pending_blank) {
                result.writer.writeAll("\n\n") catch return error.OutOfMemory;
                pending_blank = false;
            } else if (startsListItem(line)) {
                result.writer.writeByte('\n') catch return error.OutOfMemory;
            } else if (needsJoinSpace(prev, line)) {
                result.writer.writeByte(' ') catch return error.OutOfMemory;
            }
        }

        result.writer.writeAll(line) catch return error.OutOfMemory;
        prev_line = line;
    }

    return try result.toOwnedSliceSentinel(0);
}

fn startsListItem(line: []const u8) bool {
    if (std.mem.startsWith(u8, line, "- ") or
        std.mem.startsWith(u8, line, "* ") or
        std.mem.startsWith(u8, line, "+ ") or
        std.mem.startsWith(u8, line, "•") or
        std.mem.startsWith(u8, line, "◦") or
        std.mem.startsWith(u8, line, "▪") or
        std.mem.startsWith(u8, line, "▸") or
        std.mem.startsWith(u8, line, "‣") or
        std.mem.startsWith(u8, line, "· "))
    {
        return true;
    }

    var digits: usize = 0;
    while (digits < line.len and digits < 3 and std.ascii.isDigit(line[digits])) : (digits += 1) {}
    if (digits > 0 and digits < line.len) {
        const rest = line[digits..];
        if (std.mem.startsWith(u8, rest, ". ") or
            std.mem.startsWith(u8, rest, ") ") or
            std.mem.startsWith(u8, rest, "、"))
        {
            return true;
        }
    }

    return false;
}

fn needsJoinSpace(prev: []const u8, next: []const u8) bool {
    const a = lastCodepoint(prev) orelse return false;
    const b = firstCodepoint(next) orelse return false;

    if (b == '-') return false;
    if (a == '-') {
        return prev.len >= 2 and prev[prev.len - 2] == ' ';
    }
    if (a == '/') {
        return prev.len >= 2 and prev[prev.len - 2] == ' ';
    }
    if (b == '/') {
        return next.len >= 2 and next[1] == ' ';
    }

    if (isOpeningPunctuation(a) or isClosingOrAttachingPunctuation(b)) {
        return false;
    }
    if (isCjkPunctuation(a) or isCjkPunctuation(b)) {
        return false;
    }
    if (isCjkOrFullwidth(a) and isCjkOrFullwidth(b)) {
        return false;
    }

    return true;
}

fn firstCodepoint(s: []const u8) ?u21 {
    if (s.len == 0) return null;
    const seq_len = std.unicode.utf8ByteSequenceLength(s[0]) catch return null;
    if (seq_len > s.len) return null;
    return std.unicode.utf8Decode(s[0..seq_len]) catch null;
}

fn lastCodepoint(s: []const u8) ?u21 {
    if (s.len == 0) return null;
    var idx = s.len - 1;
    while (idx > 0 and (s[idx] & 0xC0) == 0x80) : (idx -= 1) {}
    const seq_len = std.unicode.utf8ByteSequenceLength(s[idx]) catch return null;
    if (idx + seq_len > s.len) return null;
    return std.unicode.utf8Decode(s[idx .. idx + seq_len]) catch null;
}

fn isOpeningPunctuation(cp: u21) bool {
    return switch (cp) {
        '(', '[', '{', 0x2018, 0x201C, 0x3008, 0x300A, 0x300C, 0x300E, 0x3010, 0xFF08, 0xFF3B, 0xFF5B => true,
        else => false,
    };
}

fn isClosingOrAttachingPunctuation(cp: u21) bool {
    return switch (cp) {
        ',', '.', ';', ':', '!', '?', ')', ']', '}', '%',
        0x2019, 0x201D, 0x3001, 0x3002, 0x3009, 0x300B, 0x300D, 0x300F, 0x3011,
        0xFF01, 0xFF09, 0xFF0C, 0xFF1A, 0xFF1B, 0xFF1F, 0xFF3D, 0xFF5D,
        => true,
        else => false,
    };
}

fn isCjkPunctuation(cp: u21) bool {
    return switch (cp) {
        0x2014, 0x2018, 0x2019, 0x201C, 0x201D, 0x2026 => true,
        0x3000...0x303F => true,
        0xFF01...0xFF0F, 0xFF1A...0xFF20, 0xFF3B...0xFF40, 0xFF5B...0xFF65 => true,
        else => false,
    };
}

fn isCjkOrFullwidth(cp: u21) bool {
    return switch (cp) {
        0x3040...0x30FF => true,
        0x3400...0x4DBF => true,
        0x4E00...0x9FFF => true,
        0xAC00...0xD7AF => true,
        0xF900...0xFAFF => true,
        0xFF00...0xFFEF => true,
        0x20000...0x323AF => true,
        else => false,
    };
}

test "select multiline Unicode table cell" {
    const testing = std.testing;
    var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
        .cols = 24,
        .rows = 8,
    });
    defer terminal.deinit(testing.allocator);

    var stream = terminal.vtStream();
    defer stream.deinit();
    stream.nextSlice(
        "┌──────┬──────┐\r\n" ++
            "│ one  │ x    │\r\n" ++
            "│ two  │ y    │\r\n" ++
            "├──────┼──────┤\r\n" ++
            "│ end  │ z    │\r\n" ++
            "└──────┴──────┘",
    );

    const screen = terminal.screens.active;
    const first = selectCell(screen, .{ .x = 3, .y = 1 }).?;
    const second = selectCell(screen, .{ .x = 3, .y = 2 }).?;
    try testing.expect(first.rectangle);
    try testing.expect(first.eql(second));
    try testing.expectEqual(
        point.Point{ .viewport = .{ .x = 1, .y = 1 } },
        screen.pages.pointFromPin(.viewport, first.start()).?,
    );
    try testing.expectEqual(
        point.Point{ .viewport = .{ .x = 6, .y = 2 } },
        screen.pages.pointFromPin(.viewport, first.end()).?,
    );
    // Clicking padding whitespace inside a non-empty cell also selects the full cell,
    // while clicking borders is still rejected.
    const pad_sel = selectCell(screen, .{ .x = 1, .y = 1 }).?;
    try testing.expect(first.eql(pad_sel));
    try testing.expect(selectCell(screen, .{ .x = 0, .y = 1 }) == null);
    try testing.expect(selectCell(screen, .{ .x = 7, .y = 1 }) == null);
}

test "select table cell rejects borders and empty cells" {
    const testing = std.testing;
    var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
        .cols = 24,
        .rows = 8,
    });
    defer terminal.deinit(testing.allocator);

    var stream = terminal.vtStream();
    defer stream.deinit();
    stream.nextSlice(
        "+---+---+\r\n" ++
            "|   | x |\r\n" ++
            "+---+---+",
    );

    const screen = terminal.screens.active;
    try testing.expect(selectCell(screen, .{ .x = 2, .y = 1 }) == null);
    try testing.expect(selectCell(screen, .{ .x = 4, .y = 1 }) == null);
}

fn testExtract(input: []const u8, coord: point.Coordinate) !?[:0]const u8 {
    const testing = std.testing;
    var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
        .cols = 24,
        .rows = 8,
    });
    defer terminal.deinit(testing.allocator);

    var stream = terminal.vtStream();
    defer stream.deinit();
    stream.nextSlice(input);

    return extractCell(testing.allocator, terminal.screens.active, coord);
}

test "extract ASCII table cell" {
    const testing = std.testing;
    const result = (try testExtract(
        "+-------+-------+\r\n" ++
            "| alpha | bravo |\r\n" ++
            "+-------+-------+",
        .{ .x = 3, .y = 1 },
    )).?;
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("alpha", result);
}

test "extract multiline Unicode table cell" {
    const testing = std.testing;
    const result = (try testExtract(
        "┌──────┬──────┐\r\n" ++
            "│ one  │ x    │\r\n" ++
            "│ two  │ y    │\r\n" ++
            "├──────┼──────┤\r\n" ++
            "│ end  │ z    │\r\n" ++
            "└──────┴──────┘",
        .{ .x = 3, .y = 1 },
    )).?;
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("one two", result);
}

test "extract wide and grapheme cell content" {
    const testing = std.testing;
    const result = (try testExtract(
        "+--------+---+\r\n" ++
            "| e\u{301} 界   | z |\r\n" ++
            "+--------+---+",
        .{ .x = 4, .y = 1 },
    )).?;
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("e\u{301} 界", result);
}

test "extract cell when content resembles a border" {
    const testing = std.testing;
    const result = (try testExtract(
        "+-----+---+\r\n" ++
            "| a|b | z |\r\n" ++
            "+-----+---+",
        .{ .x = 3, .y = 1 },
    )).?;
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("a|b", result);
}

test "strip cell padding and reflow wrapped lines" {
    const testing = std.testing;
    const result = (try testExtract(
        "+--------+---+\r\n" ++
            "|   one  | x |\r\n" ++
            "|   two  | y |\r\n" ++
            "+--------+---+",
        .{ .x = 4, .y = 1 },
    )).?;
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("one two", result);
}

test "reflow wrapped CJK and mixed prose in table cells" {
    const testing = std.testing;
    const left = try formatCellText(
        testing.allocator,
        " 主播端侧 \n 智能（On \n -device  \n AI）的开 \n 播红线风 \n 险       ",
    );
    defer testing.allocator.free(left);
    try testing.expectEqualStrings("主播端侧智能（On-device AI）的开播红线风险", left);

    const middle = try formatCellText(
        testing.allocator,
        " 架构规划在主播开播侧部署端智能（AED / ASR / \n" ++
            " VLM）以降低云端算力。但开播态手机本身已满载推流编码 \n" ++
            " 、美颜特效与连麦，CPU/GPU/内存与温控余量极紧，叠加 \n" ++
            " 端侧模型极易引发直播掉帧、卡顿、发烫降频甚至 \n" ++
            " OOM \n" ++
            " 闪退，触碰开播稳定性红线，且中低端机型覆盖受限。 ",
    );
    defer testing.allocator.free(middle);
    try testing.expectEqualStrings(
        "架构规划在主播开播侧部署端智能（AED / ASR / VLM）以降低云端算力。但开播态手机本身已满载推流编码、美颜特效与连麦，CPU/GPU/内存与温控余量极紧，叠加端侧模型极易引发直播掉帧、卡顿、发烫降频甚至 OOM 闪退，触碰开播稳定性红线，且中低端机型覆盖受限。",
        middle,
    );
}

test "preserve paragraph breaks and list items inside table cells" {
    const testing = std.testing;
    const text = try formatCellText(
        testing.allocator,
        " Summary: \n" ++
            " - First item \n" ++
            "   continued \n" ++
            " - Second item \n" ++
            "               \n" ++
            " 1. Step one \n" ++
            " 2. Step two ",
    );
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        "Summary:\n- First item continued\n- Second item\n\n1. Step one\n2. Step two",
        text,
    );
}

test "selectionString reflows table cell selection without affecting rectangle selections" {
    const testing = std.testing;
    var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
        .cols = 24,
        .rows = 8,
    });
    defer terminal.deinit(testing.allocator);

    var stream = terminal.vtStream();
    defer stream.deinit();
    stream.nextSlice(
        "┌──────┬──────┐\r\n" ++
            "│ one  │ x    │\r\n" ++
            "│ two  │ y    │\r\n" ++
            "└──────┴──────┘",
    );

    const screen = terminal.screens.active;
    const cell_sel = selectCell(screen, .{ .x = 3, .y = 1 }).?;
    try testing.expect(cell_sel.table_cell);

    const cell_str = try screen.selectionString(testing.allocator, .{ .sel = cell_sel });
    defer testing.allocator.free(cell_str);
    try testing.expectEqualStrings("one two", cell_str);

    var rect_sel = cell_sel;
    rect_sel.table_cell = false;
    const rect_str = try screen.selectionString(testing.allocator, .{ .sel = rect_sel });
    defer testing.allocator.free(rect_str);
    try testing.expectEqualStrings(" one\n two", rect_str);
}

test "reject incomplete, border, and empty cells" {
    const testing = std.testing;
    try testing.expect((try testExtract(
        "+-----+\r\n" ++
            "| value\r\n" ++
            "+-----+",
        .{ .x = 3, .y = 1 },
    )) == null);
    try testing.expect((try testExtract(
        "+-----+\r\n" ++
            "|value|\r\n" ++
            "+-----+",
        .{ .x = 0, .y = 1 },
    )) == null);
    try testing.expect((try testExtract(
        "+---+---+\r\n" ++
            "|   | x |\r\n" ++
            "+---+---+",
        .{ .x = 2, .y = 1 },
    )) == null);
}

test "reject single-column bordered layouts" {
    const testing = std.testing;
    try testing.expect((try testExtract(
        "┌──────┐\r\n" ++
            "│ text │\r\n" ++
            "└──────┘",
        .{ .x = 3, .y = 1 },
    )) == null);
    try testing.expect((try testExtract(
        "┌──────┐\r\n" ++
            "│ one  │\r\n" ++
            "├──────┤\r\n" ++
            "│ two  │\r\n" ++
            "└──────┘",
        .{ .x = 3, .y = 1 },
    )) == null);
}

test "reject prose with border-like characters" {
    const testing = std.testing;
    try testing.expect((try testExtract(
        "before +-----+ after\r\n" ++
            "ordinary | text\r\n" ++
            "after  +-----+ done",
        .{ .x = 11, .y = 1 },
    )) == null);
}

test "AGY borderless Unicode table cell selection and extraction" {
    const testing = std.testing;
    var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
        .cols = 96,
        .rows = 12,
    });
    defer terminal.deinit(testing.allocator);

    var stream = terminal.vtStream();
    defer stream.deinit();
    stream.nextSlice(
        "  Compare\r\n" ++
            "\r\n" ++
            "  Dimension   │ SSL / TLS (HTTPS / WSS)   │ E2EE (End-to-End)\r\n" ++
            "──────────────┼───────────────────────────┼───────────────────────────\r\n" ++
            "  Scope       │ Client <-> Server         │ Client <-> Target\r\n" ++
            "  Cipher      │ ECDHE + HKDF + AES-GCM    │ X25519 + HKDF + AES-256\r\n" ++
            "  PFS         │ TLS 1.3                   │ Supported",
    );

    const screen = terminal.screens.active;

    // Header cell (col 0)
    const header_text = (try extractCell(testing.allocator, screen, .{ .x = 4, .y = 2 })).?;
    defer testing.allocator.free(header_text);
    try testing.expectEqualStrings("Dimension", header_text);

    // Body cell (col 2, row 5)
    const cipher_sel = selectCell(screen, .{ .x = 46, .y = 5 }).?;
    try testing.expect(cipher_sel.table_cell);
    try testing.expect(!cipher_sel.table_block);
    const cipher_text = try screen.selectionString(testing.allocator, .{ .sel = cipher_sel });
    defer testing.allocator.free(cipher_text);
    try testing.expectEqualStrings("X25519 + HKDF + AES-256", cipher_text);

    // Clicking on vertical separator or horizontal header rule is rejected for cell selection,
    // while hasTableAt and selectTable still recognize the enclosing table.
    try testing.expect(selectCell(screen, .{ .x = 14, .y = 5 }) == null);
    try testing.expect(selectCell(screen, .{ .x = 10, .y = 3 }) == null);
    try testing.expect(hasTableAt(screen, .{ .x = 14, .y = 5 }));
    try testing.expect(hasTableAt(screen, .{ .x = 10, .y = 3 }));

    // Title line above the table is NOT part of the table.
    try testing.expect(!hasTableAt(screen, .{ .x = 4, .y = 0 }));

    // Whole-table triple-click selection & Markdown / TSV export.
    const table_sel = selectTable(screen, .{ .x = 46, .y = 5 }).?;
    try testing.expect(table_sel.table_block);
    try testing.expect(!table_sel.table_cell);
    try testing.expectEqual(
        point.Point{ .viewport = .{ .x = 0, .y = 2 } },
        screen.pages.pointFromPin(.viewport, table_sel.start()).?,
    );
    try testing.expectEqual(
        point.Point{ .viewport = .{ .x = 69, .y = 6 } },
        screen.pages.pointFromPin(.viewport, table_sel.end()).?,
    );

    const md = try screen.selectionString(testing.allocator, .{ .sel = table_sel });
    defer testing.allocator.free(md);
    try testing.expectEqualStrings(
        "| Dimension | SSL / TLS (HTTPS / WSS) | E2EE (End-to-End) |\n" ++
            "| --- | --- | --- |\n" ++
            "| Scope | Client <-> Server | Client <-> Target |\n" ++
            "| Cipher | ECDHE + HKDF + AES-GCM | X25519 + HKDF + AES-256 |\n" ++
            "| PFS | TLS 1.3 | Supported |",
        md,
    );

    const tsv = (try extractTable(testing.allocator, screen, .{ .x = 46, .y = 5 }, .tsv, null)).?;
    defer testing.allocator.free(tsv);
    try testing.expectEqualStrings(
        "Dimension\tSSL / TLS (HTTPS / WSS)\tE2EE (End-to-End)\n" ++
            "Scope\tClient <-> Server\tClient <-> Target\n" ++
            "Cipher\tECDHE + HKDF + AES-GCM\tX25519 + HKDF + AES-256\n" ++
            "PFS\tTLS 1.3\tSupported",
        tsv,
    );
}

test "AGY borderless table merges wrapped continuation rows cleanly" {
    const testing = std.testing;
    var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
        .cols = 64,
        .rows = 12,
    });
    defer terminal.deinit(testing.allocator);

    var stream = terminal.vtStream();
    defer stream.deinit();
    stream.nextSlice(
        "Key      │ Description         │ Note\r\n" ++
            "─────────┼─────────────────────┼──────────\r\n" ++
            "Encrypt  │ Client to server    │ TLS only\r\n" ++
            "         │ decrypted at proxy  │\r\n" ++
            "Forward  │ Ephemeral session   │ Enabled\r\n" ++
            "Secrecy  │                     │",
    );

    const screen = terminal.screens.active;

    // Clicking either line of the wrapped middle cell selects both lines and reflows them.
    const sel_line1 = selectCell(screen, .{ .x = 12, .y = 2 }).?;
    const sel_line2 = selectCell(screen, .{ .x = 12, .y = 3 }).?;
    try testing.expect(sel_line1.eql(sel_line2));
    const desc = try screen.selectionString(testing.allocator, .{ .sel = sel_line1 });
    defer testing.allocator.free(desc);
    try testing.expectEqualStrings("Client to server decrypted at proxy", desc);

    // Clicking either line of the wrapped first-column cell merges both lines too.
    const key_sel1 = selectCell(screen, .{ .x = 2, .y = 4 }).?;
    const key_sel2 = selectCell(screen, .{ .x = 2, .y = 5 }).?;
    try testing.expect(key_sel1.eql(key_sel2));
    const key_text = try screen.selectionString(testing.allocator, .{ .sel = key_sel1 });
    defer testing.allocator.free(key_text);
    try testing.expectEqualStrings("Forward Secrecy", key_text);

    // Whole-table Markdown collapses into 3 logical rows (header + 2 body rows).
    const md = (try extractTable(testing.allocator, screen, .{ .x = 12, .y = 2 }, .markdown, null)).?;
    defer testing.allocator.free(md);
    try testing.expectEqualStrings(
        "| Key | Description | Note |\n" ++
            "| --- | --- | --- |\n" ++
            "| Encrypt | Client to server decrypted at proxy | TLS only |\n" ++
            "| Forward Secrecy | Ephemeral session | Enabled |",
        md,
    );
}

test "raw Markdown pipe table and full-bordered table export cleanly" {
    const testing = std.testing;

    // 1. Raw Markdown pipe table (`| a | b |` with `|---|---|`)
    {
        var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
            .cols = 40,
            .rows = 8,
        });
        defer terminal.deinit(testing.allocator);

        var stream = terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice(
            "| Name  | Value |\r\n" ++
                "|-------|-------|\r\n" ++
                "| alpha | 100   |\r\n" ++
                "| beta  | 200   |",
        );
        const screen = terminal.screens.active;
        const val = (try extractCell(testing.allocator, screen, .{ .x = 11, .y = 2 })).?;
        defer testing.allocator.free(val);
        try testing.expectEqualStrings("100", val);

        const md = (try extractTable(testing.allocator, screen, .{ .x = 11, .y = 2 }, .markdown, null)).?;
        defer testing.allocator.free(md);
        try testing.expectEqualStrings(
            "| Name | Value |\n" ++
                "| --- | --- |\n" ++
                "| alpha | 100 |\n" ++
                "| beta | 200 |",
            md,
        );
    }

    // 2. Full-bordered Unicode table whole-table export
    {
        var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
            .cols = 32,
            .rows = 8,
        });
        defer terminal.deinit(testing.allocator);

        var stream = terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice(
            "┌──────┬──────┐\r\n" ++
                "│ ColA │ ColB │\r\n" ++
                "├──────┼──────┤\r\n" ++
                "│ one  │ x    │\r\n" ++
                "│ two  │ y    │\r\n" ++
                "└──────┴──────┘",
        );
        const screen = terminal.screens.active;
        const sel = selectTable(screen, .{ .x = 3, .y = 3 }).?;
        try testing.expect(sel.table_block);
        const md = try screen.selectionString(testing.allocator, .{ .sel = sel });
        defer testing.allocator.free(md);
        try testing.expectEqualStrings(
            "| ColA | ColB |\n" ++
                "| --- | --- |\n" ++
                "| one two | x y |",
            md,
        );
    }
}

test "reject borderless horizontal rule without vertical columns" {
    const testing = std.testing;
    var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
        .cols = 40,
        .rows = 6,
    });
    defer terminal.deinit(testing.allocator);

    var stream = terminal.vtStream();
    defer stream.deinit();
    stream.nextSlice(
        "Section Title\r\n" ++
            "────────────────────────\r\n" ++
            "Ordinary paragraph text",
    );
    const screen = terminal.screens.active;
    try testing.expect(!hasTableAt(screen, .{ .x = 5, .y = 0 }));
    try testing.expect(!hasTableAt(screen, .{ .x = 5, .y = 2 }));
    try testing.expect(selectCell(screen, .{ .x = 5, .y = 2 }) == null);
    try testing.expect(selectTable(screen, .{ .x = 5, .y = 2 }) == null);
}

test "AGY table selects cell from padding spaces, inter-word spaces, and blank continuation rows" {
    const testing = std.testing;
    var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
        .cols = 158,
        .rows = 12,
    });
    defer terminal.deinit(testing.allocator);

    var stream = terminal.vtStream();
    defer stream.deinit();
    stream.nextSlice(
        "   维度                                   │ WebRTC P2P（现状）                                               │ E2EE v2 Splice Relay（现状）\r\n" ++
            "  ────────────────────────────────────────┼──────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────\r\n" ++
            "   链路防窃听/篡改                        │ ✅ 有（DTLS）                                                    │ ✅ 有（TLS + AES-256-GCM）\r\n" ++
            "   正常情况下服务器能否看到内容           │ ✅ 不能（直连不经过服务器）                                      │ ✅ 不能（服务器仅零知识透传）\r\n" ++
            "   抗“信令/中继服务器作恶或被攻破”的 MITM │ ❌ 防不住（SDP 里的 DTLS 指纹经                                  │ ✅ 可防住（依赖客户端本地 TOFU 固定的 Host\r\n" ++
            "                                          │ AdeckDaemon/crates/adeck-gateway/src/hub.rs:597-601              │ 静态 X25519 公钥做双重 DH\r\n" ++
            "                                          │ 转发，未做签名或 TOFU 校验，恶意信令服可替换 SDP 指纹与 ICE      │ 认证，公钥不匹配会直接触发\r\n" ++
            "                                          │ 候选充当中间人）                                                 │ host_key_mismatch）",
    );

    const screen = terminal.screens.active;

    // Row 2, Col 1 (`✅ 有（DTLS）`): clicking on emoji, text, space between emoji and text,
    // leading padding space, or far-right trailing padding space all select the exact same cell.
    const on_emoji = selectCell(screen, .{ .x = 44, .y = 2 }).?;
    const on_text = selectCell(screen, .{ .x = 50, .y = 2 }).?;
    const on_leading_space = selectCell(screen, .{ .x = 43, .y = 2 }).?;
    const on_inter_word_space = selectCell(screen, .{ .x = 46, .y = 2 }).?;
    const on_trailing_padding = selectCell(screen, .{ .x = 90, .y = 2 }).?;

    try testing.expect(on_emoji.eql(on_text));
    try testing.expect(on_emoji.eql(on_leading_space));
    try testing.expect(on_emoji.eql(on_inter_word_space));
    try testing.expect(on_emoji.eql(on_trailing_padding));
    try testing.expectEqual(
        point.Point{ .viewport = .{ .x = 43, .y = 2 } },
        screen.pages.pointFromPin(.viewport, on_emoji.start()).?,
    );
    try testing.expectEqual(
        point.Point{ .viewport = .{ .x = 108, .y = 2 } },
        screen.pages.pointFromPin(.viewport, on_emoji.end()).?,
    );
    const dtls_str = try screen.selectionString(testing.allocator, .{ .sel = on_trailing_padding });
    defer testing.allocator.free(dtls_str);
    try testing.expectEqualStrings("✅ 有（DTLS）", dtls_str);

    // Clicking on blank continuation rows 5..7 of column 0 still selects the full 4-row cell.
    const col0_top = selectCell(screen, .{ .x = 5, .y = 4 }).?;
    const col0_blank_row = selectCell(screen, .{ .x = 10, .y = 6 }).?;
    try testing.expect(col0_top.eql(col0_blank_row));
    const col0_str = try screen.selectionString(testing.allocator, .{ .sel = col0_blank_row });
    defer testing.allocator.free(col0_str);
    try testing.expectEqualStrings("抗“信令/中继服务器作恶或被攻破”的 MITM", col0_str);

    // Clicking on any line (or trailing space) of the 4-line middle cell selects rows 4..7.
    const col1_r4 = selectCell(screen, .{ .x = 50, .y = 4 }).?;
    const col1_r5_link = selectCell(screen, .{ .x = 55, .y = 5 }).?;
    const col1_r7_pad = selectCell(screen, .{ .x = 95, .y = 7 }).?;
    try testing.expect(col1_r4.eql(col1_r5_link));
    try testing.expect(col1_r4.eql(col1_r7_pad));
    try testing.expectEqual(
        point.Point{ .viewport = .{ .x = 43, .y = 4 } },
        screen.pages.pointFromPin(.viewport, col1_r4.start()).?,
    );
    try testing.expectEqual(
        point.Point{ .viewport = .{ .x = 108, .y = 7 } },
        screen.pages.pointFromPin(.viewport, col1_r4.end()).?,
    );

    // Dividers and separator row remain rejected for cell selection.
    try testing.expect(selectCell(screen, .{ .x = 42, .y = 2 }) == null);
    try testing.expect(selectCell(screen, .{ .x = 109, .y = 2 }) == null);
    try testing.expect(selectCell(screen, .{ .x = 50, .y = 1 }) == null);
}

test "table selection works when header, separator, or outer border scrolled off viewport" {
    const testing = std.testing;

    // 1. Borderless AGY table whose header AND separator have scrolled above the viewport.
    {
        var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
            .cols = 64,
            .rows = 5,
        });
        defer terminal.deinit(testing.allocator);

        var stream = terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice(
            "ColA     │ ColB\r\n" ++
                "─────────┼─────────────────\r\n" ++
                "Row1     │ Value One\r\n" ++
                "Row2     │ Value Two\r\n" ++
                "Row3     │ Value Three\r\n" ++
                "         │ continued\r\n" ++
                "Row4     │ Value Four",
        );

        // Viewport (5 rows) now shows Row1..Row4; header + separator are in scrollback above viewport!
        const screen = terminal.screens.active;
        const sel_r3_line1 = selectCell(screen, .{ .x = 14, .y = 2 }).?;
        const sel_r3_line2_pad = selectCell(screen, .{ .x = 24, .y = 3 }).?;
        try testing.expect(sel_r3_line1.eql(sel_r3_line2_pad));
        const cell_text = try screen.selectionString(testing.allocator, .{ .sel = sel_r3_line1 });
        defer testing.allocator.free(cell_text);
        try testing.expectEqualStrings("Value Three continued", cell_text);

        // Whole-table selection & Markdown formatting still include scrolled-off header!
        const tbl_sel = selectTable(screen, .{ .x = 14, .y = 2 }).?;
        try testing.expect(tbl_sel.table_block);
        const md = try screen.selectionString(testing.allocator, .{ .sel = tbl_sel });
        defer testing.allocator.free(md);
        try testing.expectEqualStrings(
            "| ColA | ColB |\n" ++
                "| --- | --- |\n" ++
                "| Row1 | Value One |\n" ++
                "| Row2 | Value Two |\n" ++
                "| Row3 | Value Three continued |\n" ++
                "| Row4 | Value Four |",
            md,
        );
    }

    // 1b. Borderless table scrolled down by exactly 1 line so the separator sits at viewport y = 0.
    {
        var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
            .cols = 64,
            .rows = 5,
        });
        defer terminal.deinit(testing.allocator);

        var stream = terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice(
            "ColA     │ ColB\r\n" ++
                "─────────┼─────────────────\r\n" ++
                "Row1     │ Value One\r\n" ++
                "Row2     │ Value Two\r\n" ++
                "Row3     │ Value Three\r\n" ++
                "Row4     │ Value Four",
        );
        // 6 total lines in 5 rows -> header is scrolled 1 line into scrollback;
        // separator is at viewport y = 0, Row1 at y = 1.
        const screen = terminal.screens.active;
        const sel = selectCell(screen, .{ .x = 22, .y = 1 }).?;
        const txt = try screen.selectionString(testing.allocator, .{ .sel = sel });
        defer testing.allocator.free(txt);
        try testing.expectEqualStrings("Value One", txt);
    }

    // 2. Bordered Unicode table whose top border scrolled above the viewport.
    {
        var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
            .cols = 24,
            .rows = 4,
        });
        defer terminal.deinit(testing.allocator);

        var stream = terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice(
            "┌──────┬──────┐\r\n" ++
                "│ one  │ x    │\r\n" ++
                "├──────┼──────┤\r\n" ++
                "│ two  │ y    │\r\n" ++
                "│ thr  │ z    │\r\n" ++
                "└──────┴──────┘",
        );

        const screen = terminal.screens.active;
        // Viewport (4 rows) shows `├──────┼──────┤` at y=0, `two` at y=1, `thr` at y=2, `└──────┴──────┘` at y=3.
        const sel = selectCell(screen, .{ .x = 5, .y = 1 }).?;
        const text = try screen.selectionString(testing.allocator, .{ .sel = sel });
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("two thr", text);
    }
}

test "AGY borderless table merges 3-line wrapped column 0 without splitting" {
    const testing = std.testing;
    var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
        .cols = 48,
        .rows = 8,
    });
    defer terminal.deinit(testing.allocator);

    var stream = terminal.vtStream();
    defer stream.deinit();
    stream.nextSlice(
        "Title    │ Value\r\n" ++
            "─────────┼──────────────\r\n" ++
            "LineOne  │ OK\r\n" ++
            "LineTwo  │\r\n" ++
            "LineThr  │\r\n" ++
            "NextKey  │ Done",
    );

    const screen = terminal.screens.active;
    const s1 = selectCell(screen, .{ .x = 2, .y = 2 }).?;
    const s2 = selectCell(screen, .{ .x = 2, .y = 3 }).?;
    const s3 = selectCell(screen, .{ .x = 2, .y = 4 }).?;
    try testing.expect(s1.eql(s2));
    try testing.expect(s1.eql(s3));

    const txt = try screen.selectionString(testing.allocator, .{ .sel = s3 });
    defer testing.allocator.free(txt);
    try testing.expectEqualStrings("LineOne LineTwo LineThr", txt);
}

test "GFM alignment colons and spaced borderless separators are recognized" {
    const testing = std.testing;

    // 1. GFM pipe table with alignment colons and spaces (`| :---  | :----: | ----: |`)
    {
        var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
            .cols = 48,
            .rows = 6,
        });
        defer terminal.deinit(testing.allocator);

        var stream = terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice(
            "| Left  | Center | Right |\r\n" ++
                "| :---  | :----: | ----: |\r\n" ++
                "| a     | b      | c     |",
        );
        const screen = terminal.screens.active;
        const val = (try extractCell(testing.allocator, screen, .{ .x = 12, .y = 2 })).?;
        defer testing.allocator.free(val);
        try testing.expectEqualStrings("b", val);
    }

    // 2. Spaced ASCII borderless separator (`--- | ---`)
    {
        var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
            .cols = 32,
            .rows = 6,
        });
        defer terminal.deinit(testing.allocator);

        var stream = terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice(
            "Key  | Value\r\n" ++
                "---- | -----\r\n" ++
                "foo  | bar",
        );
        const screen = terminal.screens.active;
        const sel = selectCell(screen, .{ .x = 10, .y = 2 }).?;
        const val = try screen.selectionString(testing.allocator, .{ .sel = sel });
        defer testing.allocator.free(val);
        try testing.expectEqualStrings("bar", val);
    }

    // 3. Plus-delimited separator without outer top/bottom borders (`+---+---+`)
    {
        var terminal = try @import("Terminal.zig").init(testing.io, testing.allocator, .{
            .cols = 32,
            .rows = 6,
        });
        defer terminal.deinit(testing.allocator);

        var stream = terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice(
            "| Key | Value |\r\n" ++
                "+-----+-------+\r\n" ++
                "| foo | bar   |",
        );
        const screen = terminal.screens.active;
        const sel = selectCell(screen, .{ .x = 11, .y = 2 }).?;
        const val = try screen.selectionString(testing.allocator, .{ .sel = sel });
        defer testing.allocator.free(val);
        try testing.expectEqualStrings("bar", val);
    }
}
