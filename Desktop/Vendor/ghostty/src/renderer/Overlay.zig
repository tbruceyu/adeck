/// The debug overlay that can be drawn on top of the terminal
/// during the rendering process.
///
/// This is implemented by doing all the drawing on the CPU via z2d,
/// since the debug overlay isn't that common, z2d is pretty fast, and
/// it simplifies our implementation quite a bit by not relying on us
/// having a bunch of shaders that we have to write per-platform.
///
/// Initialize the overlay, apply features with `applyFeatures`, then
/// get the resulting image with `pendingImage` to upload to the GPU.
/// This works in concert with `renderer.image.State` to simplify. Draw
/// it on the GPU as an image composited on top of the terminal output.
const Overlay = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const z2d = @import("z2d");
const terminal = @import("../terminal/main.zig");
const size = @import("size.zig");
const Size = size.Size;
const CellSize = size.CellSize;
const Image = @import("image.zig").Image;
const global = @import("../global.zig");

const log = std.log.scoped(.renderer_overlay);

/// The colors we use for overlays.
pub const Color = enum {
    hyperlink, // light blue
    semantic_prompt, // orange/gold
    semantic_input, // cyan

    pub fn rgb(self: Color) z2d.pixel.RGB {
        return switch (self) {
            .hyperlink => .{ .r = 180, .g = 180, .b = 255 },
            .semantic_prompt => .{ .r = 255, .g = 200, .b = 64 },
            .semantic_input => .{ .r = 64, .g = 200, .b = 255 },
        };
    }

    /// The fill color for rectangles.
    pub fn rectFill(self: Color) z2d.Pixel {
        return self.alphaPixel(96);
    }

    /// The border color for rectangles.
    pub fn rectBorder(self: Color) z2d.Pixel {
        return self.alphaPixel(200);
    }

    /// The raw RGB as a pixel.
    pub fn pixel(self: Color) z2d.Pixel {
        return self.rgb().asPixel();
    }

    fn alphaPixel(self: Color, alpha: u8) z2d.Pixel {
        var rgba: z2d.pixel.RGBA = .fromPixel(self.pixel());
        rgba.a = alpha;
        return rgba.multiply().asPixel();
    }
};

/// The surface we're drawing our overlay to.
surface: z2d.Surface,

/// Cell size information so we can map grid coordinates to pixels.
cell_size: CellSize,

/// The set of available features and their configuration.
pub const Feature = union(enum) {
    highlight_hyperlinks,
    semantic_prompts,
    block_spotlight: BlockSpotlight,
    autosuggest_hint: AutosuggestHint,
};

/// A small rounded "→" pill drawn just after an inline command autosuggestion
/// to hint the accept key. `col`/`row` are viewport grid cells marking the
/// pill's left edge and row (i.e. the cell just past the ghost suffix).
pub const AutosuggestHint = struct {
    col: usize,
    row: usize,
};

/// Flash the focused command line [start_y, end_y). All values are in viewport
/// grid cells.
pub const BlockSpotlight = struct {
    start_y: usize,
    end_y: usize,
    rows: usize,
    cols: usize,
    elapsed_ms: u64,
};

pub const InitError = Allocator.Error || error{
    // The terminal dimensions are invalid to support an overlay.
    // Either too small or too big.
    InvalidDimensions,
};

/// Initialize a new, blank overlay.
pub fn init(alloc: Allocator, sz: Size) InitError!Overlay {
    // Our surface does NOT need to take into account padding because
    // we render the overlay using the image subsystem and shaders which
    // already take that into account.
    const term_size = sz.terminal();
    var sfc = z2d.Surface.initPixel(
        .{ .rgba = .{ .r = 0, .g = 0, .b = 0, .a = 0 } },
        alloc,
        std.math.cast(i32, term_size.width) orelse
            return error.InvalidDimensions,
        std.math.cast(i32, term_size.height) orelse
            return error.InvalidDimensions,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidWidth, error.InvalidHeight => return error.InvalidDimensions,
    };
    errdefer sfc.deinit(alloc);

    return .{
        .surface = sfc,
        .cell_size = sz.cell,
    };
}

pub fn deinit(self: *Overlay, alloc: Allocator) void {
    self.surface.deinit(alloc);
}

/// Returns a pending image that can be used to copy, convert, upload, etc.
pub fn pendingImage(self: *const Overlay) Image.Pending {
    return .{
        .width = @intCast(self.surface.getWidth()),
        .height = @intCast(self.surface.getHeight()),
        .pixel_format = .rgba,
        .data = @ptrCast(self.surface.image_surface_rgba.buf.ptr),
    };
}

/// Clear the overlay.
pub fn reset(self: *Overlay) void {
    self.surface.paintPixel(.{ .rgba = .{
        .r = 0,
        .g = 0,
        .b = 0,
        .a = 0,
    } });
}

/// Apply the given features to this overlay. This will draw on top of
/// any pre-existing content in the overlay.
pub fn applyFeatures(
    self: *Overlay,
    alloc: Allocator,
    state: *const terminal.RenderState,
    features: []const Feature,
) void {
    for (features) |f| switch (f) {
        .highlight_hyperlinks => self.highlightHyperlinks(
            alloc,
            state,
        ),
        .semantic_prompts => self.highlightSemanticPrompts(
            alloc,
            state,
        ),
        .block_spotlight => |v| self.drawBlockSpotlight(alloc, v),
        .autosuggest_hint => |v| self.drawAutosuggestHint(alloc, v),
    };
}

/// Draw a small rounded "→" pill at the given grid cell (its left edge). The
/// pill is muted so it reads as a hint rather than terminal content.
fn drawAutosuggestHint(self: *Overlay, alloc: Allocator, v: AutosuggestHint) void {
    self.drawAutosuggestHintImpl(alloc, v) catch |err| {
        log.warn("error drawing autosuggest hint: {}", .{err});
    };
}

fn autosuggestPillPixel(comptime kind: enum { fill, border, arrow }) z2d.Pixel {
    var rgba: z2d.pixel.RGBA = switch (kind) {
        .fill => .{ .r = 128, .g = 128, .b = 128, .a = 56 },
        .border => .{ .r = 175, .g = 175, .b = 175, .a = 150 },
        .arrow => .{ .r = 215, .g = 215, .b = 215, .a = 225 },
    };
    return rgba.multiply().asPixel();
}

fn drawAutosuggestHintImpl(self: *Overlay, alloc: Allocator, v: AutosuggestHint) !void {
    const cw: f64 = @floatFromInt(self.cell_size.width);
    const ch: f64 = @floatFromInt(self.cell_size.height);
    if (cw <= 0 or ch <= 0) return;

    const cell_x: f64 = @floatFromInt(try std.math.mul(usize, v.col, self.cell_size.width));
    const cell_y: f64 = @floatFromInt(try std.math.mul(usize, v.row, self.cell_size.height));

    // Pill geometry: a capsule a bit shorter than a cell, ~1.4 cells wide,
    // vertically centered on the row, with a small gap after the ghost text.
    const height = @max(8.0, ch * 0.72);
    const width = @max(height + 6.0, cw * 1.4);
    const x0 = cell_x + cw * 0.28;
    const y0 = cell_y + (ch - height) / 2.0;
    const r = height / 2.0;
    const cy = y0 + r;
    const cx_l = x0 + r;
    const cx_r = x0 + width - r;
    const half_pi = std.math.pi / 2.0;

    var ctx: z2d.Context = .init(global.io(), alloc, &self.surface);
    defer ctx.deinit();
    ctx.setAntiAliasingMode(.default);

    // Capsule outline: top edge, right cap, bottom edge, left cap.
    try ctx.moveTo(cx_l, y0);
    try ctx.lineTo(cx_r, y0);
    try ctx.arc(cx_r, cy, r, -half_pi, half_pi);
    try ctx.lineTo(cx_l, y0 + height);
    try ctx.arc(cx_l, cy, r, half_pi, 3.0 * half_pi);
    try ctx.closePath();

    ctx.setSourceToPixel(autosuggestPillPixel(.fill));
    try ctx.fill();
    ctx.setLineWidth(1);
    ctx.setSourceToPixel(autosuggestPillPixel(.border));
    try ctx.stroke();

    // Arrow "→": a horizontal shaft with a small chevron head.
    ctx.resetPath();
    const mid_y = cy;
    const ax0 = x0 + width * 0.30;
    const ax1 = x0 + width * 0.70;
    const head = height * 0.22;
    try ctx.moveTo(ax0, mid_y);
    try ctx.lineTo(ax1, mid_y);
    try ctx.moveTo(ax1 - head, mid_y - head);
    try ctx.lineTo(ax1, mid_y);
    try ctx.lineTo(ax1 - head, mid_y + head);
    ctx.setLineWidth(1.25);
    ctx.setSourceToPixel(autosuggestPillPixel(.arrow));
    try ctx.stroke();
}

/// A white overlay pixel with the given alpha (premultiplied).
fn scrimPixel(alpha: u8) z2d.Pixel {
    var rgba: z2d.pixel.RGBA = .{ .r = 255, .g = 255, .b = 255, .a = alpha };
    return rgba.multiply().asPixel();
}

const transparent_pixel: z2d.Pixel = .{ .rgba = .{ .r = 0, .g = 0, .b = 0, .a = 0 } };

/// Flash the focused command line for history-sidebar jumps.
fn drawBlockSpotlight(self: *Overlay, alloc: Allocator, v: BlockSpotlight) void {
    if (v.cols == 0 or v.rows == 0 or v.start_y >= v.end_y) return;

    // 1s total duration is handled by Surface; draw 4 faster blink cycles within it.
    // Use elapsed time from the click so every history click restarts from the
    // bright phase instead of inheriting the wall-clock phase.
    const phase = @mod(@divTrunc(v.elapsed_ms, 125), 2);
    const fill = scrimPixel(if (phase == 0) 150 else 0);
    const border = scrimPixel(if (phase == 0) 255 else 70);

    self.highlightGridRect(alloc, 0, v.start_y, v.cols, v.end_y - v.start_y, border, fill) catch |err| {
        log.warn("error drawing command-line flash: {}", .{err});
    };
}

/// Add rectangles around contiguous hyperlinks in the render state.
///
/// Note: this currently doesn't take into account unique hyperlink IDs
/// because the render state doesn't contain this. This will be added
/// later.
fn highlightHyperlinks(
    self: *Overlay,
    alloc: Allocator,
    state: *const terminal.RenderState,
) void {
    const border_color = Color.hyperlink.rectBorder();
    const fill_color = Color.hyperlink.rectFill();

    const row_slice = state.row_data.slice();
    const row_raw = row_slice.items(.raw);
    const row_cells = row_slice.items(.cells);
    for (row_raw, row_cells, 0..) |row, cells, y| {
        if (!row.hyperlink) continue;

        const cells_slice = cells.slice();
        const raw_cells = cells_slice.items(.raw);

        var x: usize = 0;
        while (x < raw_cells.len) {
            // Skip cells without hyperlinks
            if (!raw_cells[x].hyperlink) {
                x += 1;
                continue;
            }

            // Found start of a hyperlink run
            const start_x = x;

            // Find end of contiguous hyperlink cells
            while (x < raw_cells.len and raw_cells[x].hyperlink) x += 1;
            const end_x = x;

            self.highlightGridRect(
                alloc,
                start_x,
                y,
                end_x - start_x,
                1,
                border_color,
                fill_color,
            ) catch |err| {
                std.log.warn("Error drawing hyperlink border: {}", .{err});
            };
        }
    }
}

fn highlightSemanticPrompts(
    self: *Overlay,
    alloc: Allocator,
    state: *const terminal.RenderState,
) void {
    const row_slice = state.row_data.slice();
    const row_raw = row_slice.items(.raw);
    const row_cells = row_slice.items(.cells);

    // Highlight the row-level semantic prompt bars. The prompts are easy
    // because they're part of the row metadata.
    {
        const prompt_border = Color.semantic_prompt.rectBorder();
        const prompt_fill = Color.semantic_prompt.rectFill();

        var y: usize = 0;
        while (y < row_raw.len) {
            // If its not a semantic prompt row, skip it.
            if (row_raw[y].semantic_prompt == .none) {
                y += 1;
                continue;
            }

            // Find the full length of the semantic prompt row by connecting
            // all continuations.
            const start_y = y;
            y += 1;
            while (y < row_raw.len and
                row_raw[y].semantic_prompt == .prompt_continuation)
            {
                y += 1;
            }
            const end_y = y; // Exclusive

            const bar_width = @min(@as(usize, 5), self.cell_size.width);
            self.highlightPixelRect(
                alloc,
                0,
                start_y,
                bar_width,
                end_y - start_y,
                prompt_border,
                prompt_fill,
            ) catch |err| {
                log.warn("Error drawing semantic prompt bar: {}", .{err});
            };
        }
    }

    // Highlight contiguous semantic cells within rows.
    for (row_cells, 0..) |cells, y| {
        const cells_slice = cells.slice();
        const raw_cells = cells_slice.items(.raw);

        var x: usize = 0;
        while (x < raw_cells.len) {
            const cell = raw_cells[x];
            const content = cell.semantic_content;
            const start_x = x;

            // We skip output because its just the rest of the non-prompt
            // parts and it makes the overlay too noisy.
            if (cell.semantic_content == .output) {
                x += 1;
                continue;
            }

            // Find the end of this content.
            x += 1;
            while (x < raw_cells.len) {
                const next = raw_cells[x];
                if (next.semantic_content != content) break;
                x += 1;
            }

            const color: Color = switch (content) {
                .prompt => .semantic_prompt,
                .input => .semantic_input,
                .output => unreachable,
            };

            self.highlightGridRect(
                alloc,
                start_x,
                y,
                x - start_x,
                1,
                color.rectBorder(),
                color.rectFill(),
            ) catch |err| {
                log.warn("Error drawing semantic content highlight: {}", .{err});
            };
        }
    }
}

/// Creates a rectangle for highlighting a grid region. x/y/width/height
/// are all in grid cells.
fn highlightGridRect(
    self: *Overlay,
    alloc: Allocator,
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    border_color: z2d.Pixel,
    fill_color: z2d.Pixel,
) !void {
    // All math below uses checked arithmetic to avoid overflows. The
    // inputs aren't trusted and the path this is in isn't hot enough
    // to wrarrant unsafe optimizations.

    // Calculate our width/height in pixels.
    const px_width = std.math.cast(i32, try std.math.mul(
        usize,
        width,
        self.cell_size.width,
    )) orelse return error.Overflow;
    const px_height = std.math.cast(i32, try std.math.mul(
        usize,
        height,
        self.cell_size.height,
    )) orelse return error.Overflow;

    // Calculate pixel coordinates
    const start_x: f64 = @floatFromInt(std.math.cast(i32, try std.math.mul(
        usize,
        x,
        self.cell_size.width,
    )) orelse return error.Overflow);
    const start_y: f64 = @floatFromInt(std.math.cast(i32, try std.math.mul(
        usize,
        y,
        self.cell_size.height,
    )) orelse return error.Overflow);
    const end_x: f64 = start_x + @as(f64, @floatFromInt(px_width));
    const end_y: f64 = start_y + @as(f64, @floatFromInt(px_height));

    // Grab our context to draw
    var ctx: z2d.Context = .init(global.io(), alloc, &self.surface);
    defer ctx.deinit();

    // Don't need AA because we use sharp edges
    ctx.setAntiAliasingMode(.none);
    // Can use hairline since we have 1px borders
    ctx.setHairline(true);

    // Draw rectangle path
    try ctx.moveTo(start_x, start_y);
    try ctx.lineTo(end_x, start_y);
    try ctx.lineTo(end_x, end_y);
    try ctx.lineTo(start_x, end_y);
    try ctx.closePath();

    // Fill
    ctx.setSourceToPixel(fill_color);
    try ctx.fill();

    // Border
    ctx.setLineWidth(1);
    ctx.setSourceToPixel(border_color);
    try ctx.stroke();
}

/// Creates a rectangle for highlighting a region. x/y are grid cells and
/// width/height are pixels.
fn highlightPixelRect(
    self: *Overlay,
    alloc: Allocator,
    x: usize,
    y: usize,
    width_px: usize,
    height: usize,
    border_color: z2d.Pixel,
    fill_color: z2d.Pixel,
) !void {
    const px_width = std.math.cast(i32, width_px) orelse return error.Overflow;
    const px_height = std.math.cast(i32, try std.math.mul(
        usize,
        height,
        self.cell_size.height,
    )) orelse return error.Overflow;

    const start_x: f64 = @floatFromInt(std.math.cast(i32, try std.math.mul(
        usize,
        x,
        self.cell_size.width,
    )) orelse return error.Overflow);
    const start_y: f64 = @floatFromInt(std.math.cast(i32, try std.math.mul(
        usize,
        y,
        self.cell_size.height,
    )) orelse return error.Overflow);
    const end_x: f64 = start_x + @as(f64, @floatFromInt(px_width));
    const end_y: f64 = start_y + @as(f64, @floatFromInt(px_height));

    var ctx: z2d.Context = .init(global.io(), alloc, &self.surface);
    defer ctx.deinit();

    ctx.setAntiAliasingMode(.none);
    ctx.setHairline(true);

    try ctx.moveTo(start_x, start_y);
    try ctx.lineTo(end_x, start_y);
    try ctx.lineTo(end_x, end_y);
    try ctx.lineTo(start_x, end_y);
    try ctx.closePath();

    ctx.setSourceToPixel(fill_color);
    try ctx.fill();

    ctx.setLineWidth(1);
    ctx.setSourceToPixel(border_color);
    try ctx.stroke();
}
