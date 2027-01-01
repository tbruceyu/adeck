//! Wrapped file path and URL link detection across hard line breaks.
//!
//! CLI TUIs (e.g. Claude Code, Codex, AGY) commonly wrap long paths and URLs
//! at a narrower column than the terminal viewport using hard newlines plus
//! continuation indentation or box-drawing borders, without setting the
//! terminal's soft-wrap (`row.wrap`) flag.
//!
//! This module provides two focused, bounded heuristics:
//! 1. Selection-guided heuristic (`selectionWrappedLinkAtPin`): activates only
//!    when the user has an active multi-line text selection containing the
//!    cursor, and stitches both wrapped local file paths (verified on disk)
//!    and wrapped URLs across hard line breaks inside the selection.
//! 2. Cursor-only wrapped local file path heuristic (`cursorWrappedFileLinkAtPin`):
//!    activates only for the cursor's immediate neighborhood (up to
//!    `max_wrap_lines` lines) when Cmd/Ctrl-hovering, and only accepts
//!    multi-line stitched local paths that are verified to exist on disk.
const std = @import("std");
const Allocator = std.mem.Allocator;
const oni = @import("oniguruma");
const terminal = @import("terminal/main.zig");
const configpkg = @import("config.zig");

/// Maximum number of hard-wrapped lines stitched together for cursor-only
/// local file path detection.
pub const max_wrap_lines: usize = 4;

/// Maximum rows and bytes inspected for selection-guided wrapped links so
/// large selections (such as Select All) return immediately in O(1).
pub const max_selection_rows: usize = 12;
pub const max_selection_bytes: usize = 8192;

/// Retry budget matching `terminal.StringMap` for Oniguruma searches.
const oni_search_retry_limit = 100_000;

/// A resolved wrapped link spanning multiple hard-wrapped screen lines.
pub const Result = struct {
    selection: terminal.Selection,
    /// Owned stitched/resolved target string (allocated with the caller's
    /// allocator).
    target: []const u8,

    pub fn deinit(self: Result, alloc: Allocator) void {
        alloc.free(self.target);
    }
};

/// Callback interface for resolving a single local path candidate (handling
/// `~`, `pwd`, and optional `:line[:col]` suffix) and verifying disk existence.
pub const Resolver = struct {
    ctx: *anyopaque,
    resolve_single_fn: *const fn (ctx: *anyopaque, candidate: []const u8) Allocator.Error!?[]const u8,

    pub fn resolveSingle(self: Resolver, candidate: []const u8) Allocator.Error!?[]const u8 {
        return self.resolve_single_fn(self.ctx, candidate);
    }
};

pub const Segment = struct {
    start: usize,
    end: usize,
};

/// Returns true for vertical TUI box-drawing / table border codepoints that
/// frequently frame wrapped text lines.
pub fn isBorderCodepoint(cp: u21) bool {
    return switch (cp) {
        '|',
        0x2502, // │ BOX DRAWINGS LIGHT VERTICAL
        0x2503, // ┃ BOX DRAWINGS HEAVY VERTICAL
        0x2506, // ┆ BOX DRAWINGS LIGHT TRIPLE DASH VERTICAL
        0x2507, // ┇ BOX DRAWINGS HEAVY TRIPLE DASH VERTICAL
        0x250A, // ┊ BOX DRAWINGS LIGHT QUADRUPLE DASH VERTICAL
        0x250B, // ┋ BOX DRAWINGS HEAVY QUADRUPLE DASH VERTICAL
        0x2551, // ║ BOX DRAWINGS DOUBLE VERTICAL
        0x258C, // ▌ LEFT HALF BLOCK
        0x258D, // ▍ LEFT THREE EIGHTHS BLOCK
        0x258E, // ▎ LEFT ONE QUARTER BLOCK
        0x258F, // ▏ LEFT ONE EIGHTH BLOCK
        0x2595, // ▕ RIGHT ONE EIGHTH BLOCK
        => true,
        else => false,
    };
}

fn isLeftContinuationPrefix(cp: u21) bool {
    return isBorderCodepoint(cp) or cp == '>';
}

fn isAsciiSpace(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\r';
}

/// Returns the trimmed `[start, end)` byte range of a single line, optionally
/// stripping leading continuation indent (+ one left border/quote prefix) and
/// trailing whitespace (+ one right border).
///
/// Shared between link stitching and multi-line underline rendering so both
/// agree on exactly which cells belong to the wrapped content.
pub fn trimmedSegmentForLine(
    line: []const u8,
    trim_leading: bool,
    trim_trailing: bool,
) Segment {
    var start: usize = 0;
    var end: usize = line.len;

    if (trim_leading) {
        while (start < end and isAsciiSpace(line[start])) start += 1;
        if (start < end) {
            if (decodeFirstCodepoint(line[start..end])) |first| {
                if (isLeftContinuationPrefix(first.cp)) {
                    start += first.len;
                    while (start < end and isAsciiSpace(line[start])) start += 1;
                }
            }
        }
    }

    if (trim_trailing) {
        while (end > start and isAsciiSpace(line[end - 1])) end -= 1;
        if (end > start) {
            if (decodeLastCodepoint(line[start..end])) |last| {
                if (isBorderCodepoint(last.cp)) {
                    end -= last.len;
                    while (end > start and isAsciiSpace(line[end - 1])) end -= 1;
                }
            }
        }
    }

    return .{ .start = start, .end = end };
}

/// Selection-guided wrapped link heuristic.
///
/// Activates only when `screen.selection` is non-null, contains `mouse_pin`,
/// spans a hard line break within bounded row/byte limits, and produces a
/// stitched URL or existing local file path crossing a line break.
pub fn selectionWrappedLinkAtPin(
    alloc: Allocator,
    screen: *terminal.Screen,
    mouse_pin: terminal.Pin,
    open_regexes: []const oni.Regex,
    resolver: Resolver,
) !?Result {
    const sel = screen.selection orelse return null;
    if (!sel.contains(screen, mouse_pin)) return null;

    // Fast O(1) row-span guard so Select All or large selections bail out
    // without formatting or scanning.
    const start_pt = screen.pages.pointFromPin(.screen, sel.start()) orelse return null;
    const end_pt = screen.pages.pointFromPin(.screen, sel.end()) orelse return null;
    if (end_pt.screen.y >= start_pt.screen.y and
        (end_pt.screen.y - start_pt.screen.y) > max_selection_rows)
    {
        return null;
    }

    const strmap = try screen.selectionStringMap(alloc, .{
        .sel = sel,
        .trim = false,
    });
    defer strmap.deinit(alloc);

    if (strmap.string.len == 0 or strmap.string.len > max_selection_bytes) return null;
    if (std.mem.indexOfScalar(u8, strmap.string, '\n') == null) return null;

    // Pass 1: Direct join (no space inserted across line breaks) handles both
    // wrapped URLs and mid-token wrapped file paths (e.g. `navba\n    r.mp4`).
    if (try matchSelectionStitched(
        alloc,
        screen,
        mouse_pin,
        strmap,
        open_regexes,
        resolver,
        .{ .join_with_space = false, .allow_urls = true },
    )) |res| {
        return res;
    }

    // Pass 2: Space join handles local file paths with real spaces that wrapped
    // at a space boundary (e.g. `/Users/me/My\n    Documents/file.pdf`).
    // Restricted to disk-verified local paths (never URLs).
    if (try matchSelectionStitched(
        alloc,
        screen,
        mouse_pin,
        strmap,
        open_regexes,
        resolver,
        .{ .join_with_space = true, .allow_urls = false },
    )) |res| {
        return res;
    }

    return null;
}

/// Cursor-only wrapped local file path heuristic.
///
/// Inspects only the cursor's logical line and at most `max_wrap_lines - 1`
/// adjacent hard-wrapped lines above/below `mouse_pin`. Returns a result only
/// when a multi-line stitched local path is verified to exist on disk.
pub fn cursorWrappedFileLinkAtPin(
    alloc: Allocator,
    screen: *terminal.Screen,
    mouse_pin: terminal.Pin,
    open_regexes: []const oni.Regex,
    resolver: Resolver,
) !?Result {
    // Fast bail-out if the hovered cell itself is empty or ASCII whitespace.
    const hover_cell = mouse_pin.rowAndCell().cell;
    if (!hover_cell.hasText()) return null;
    const hover_cp = hover_cell.codepoint();
    if (hover_cp == 0 or hover_cp == ' ' or hover_cp == '\t') return null;

    const expected_semantic = hover_cell.semantic_content;

    const cur_sel = screen.selectLine(.{
        .pin = mouse_pin,
        .whitespace = null,
        .semantic_prompt_boundary = true,
    }) orelse return null;

    const cur_map = try screen.selectionStringMap(alloc, .{
        .sel = cur_sel,
        .trim = false,
    });
    defer cur_map.deinit(alloc);

    const cur_bounds = trimmedSegmentForLine(cur_map.string, true, true);
    if (cur_bounds.start >= cur_bounds.end) return null;

    // Case A: Cursor is on the starting line of a wrapped path (either inside
    // an end-of-line regex path match or inside the trailing path token).
    if (try findEndOfLinePathAnchor(cur_map, cur_bounds, open_regexes)) |anchor| {
        const anchor_sel = terminal.Selection.init(anchor.start_pin, anchor.end_pin, false);
        if (anchor_sel.contains(screen, mouse_pin)) {
            if (try extendAnchorDownward(
                alloc,
                screen,
                mouse_pin,
                expected_semantic,
                cur_sel,
                cur_map.string[anchor.start_idx..anchor.end_idx],
                anchor.start_pin,
                resolver,
            )) |res| {
                return res;
            }
        }
    }

    // Case B: Cursor is on a continuation line (e.g. `    r.mp4`). Only
    // trigger upward probing if the cursor lies inside this line's leading
    // continuation token so hovering mid-line prose costs zero extra work.
    if (startsWithListMarker(cur_map.string[cur_bounds.start..cur_bounds.end])) return null;
    const first_tok_end = extractLeadingTokenEnd(cur_map.string, cur_bounds.start, cur_bounds.end);
    if (first_tok_end <= cur_bounds.start) return null;

    const tok_start_pin = cur_map.map.get(cur_bounds.start) orelse return null;
    const tok_end_pin = cur_map.map.get(first_tok_end - 1) orelse return null;
    const tok_sel = terminal.Selection.init(tok_start_pin, tok_end_pin, false);
    if (!tok_sel.contains(screen, mouse_pin)) return null;

    // Walk upward at most `max_wrap_lines - 1` hard-wrapped lines to find the
    // starting line that ends with a path prefix.
    var prev_sel = cur_sel;
    var step: usize = 1;
    while (step < max_wrap_lines) : (step += 1) {
        const anc_sel = adjacentLogicalLine(screen, prev_sel, .up, expected_semantic) orelse break;
        const anc_map = try screen.selectionStringMap(alloc, .{
            .sel = anc_sel,
            .trim = false,
        });
        defer anc_map.deinit(alloc);

        const anc_bounds = trimmedSegmentForLine(anc_map.string, true, true);
        if (anc_bounds.start >= anc_bounds.end) break;

        if (try findEndOfLinePathAnchor(anc_map, anc_bounds, open_regexes)) |anchor| {
            if (try extendAnchorDownward(
                alloc,
                screen,
                mouse_pin,
                expected_semantic,
                anc_sel,
                anc_map.string[anchor.start_idx..anchor.end_idx],
                anchor.start_pin,
                resolver,
            )) |res| {
                return res;
            }
        }

        // Only continue walking further up if this ancestor line is itself a
        // full-line path continuation segment (for 3- or 4-line wrapped paths).
        if (startsWithListMarker(anc_map.string[anc_bounds.start..anc_bounds.end])) break;
        const anc_tok_end = extractLeadingTokenEnd(anc_map.string, anc_bounds.start, anc_bounds.end);
        if (anc_tok_end < anc_bounds.end) break;

        prev_sel = anc_sel;
    }

    return null;
}

const Anchor = struct {
    start_idx: usize,
    end_idx: usize,
    start_pin: terminal.Pin,
    end_pin: terminal.Pin,
};

/// Finds a non-URL path candidate on `line_map` that reaches the end of the
/// line's trimmed content (`bounds.end`), preferring a regex path match and
/// falling back to the trailing path-like token (for bare relative paths
/// wrapped before their extension, e.g. `App/src/Surf` + `\n    ace.zig`).
fn findEndOfLinePathAnchor(
    line_map: terminal.StringMap,
    bounds: Segment,
    open_regexes: []const oni.Regex,
) !?Anchor {
    if (bounds.start >= bounds.end) return null;

    var best_start: ?usize = null;
    var best_end: usize = 0;

    // 1. Check configured `.open` regexes for a match reaching `bounds.end`
    // (or `bounds.end - 1` when ending with a trailing `:` for `:line` wraps).
    for (open_regexes) |regex| {
        var offset: usize = 0;
        while (offset < bounds.end) {
            const m = (try searchRegexBounded(regex, line_map.string[offset..bounds.end])) orelse break;
            const m_start = offset + m.start;
            const m_end = offset + m.end;
            if (m_end <= offset) break;
            offset = m_end;

            const reaches_end = (m_end == bounds.end) or
                (m_end + 1 == bounds.end and line_map.string[m_end] == ':');
            if (!reaches_end) continue;

            const matched = line_map.string[m_start..bounds.end];
            if (isExplicitUrl(matched) or isBareWebHost(matched)) continue;

            best_start = m_start;
            best_end = bounds.end;
        }
    }

    if (best_start) |s| {
        const start_pin = line_map.map.get(s) orelse return null;
        const end_pin = line_map.map.get(best_end - 1) orelse return null;
        return .{
            .start_idx = s,
            .end_idx = best_end,
            .start_pin = start_pin,
            .end_pin = end_pin,
        };
    }

    // 2. Fallback: trailing path-like token reaching `bounds.end` (covers bare
    // relative paths without a dot on line 1, e.g. `App/src/Surf`, and bare
    // filenames in `pwd` wrapped mid-name).
    const tok_start = extractTrailingTokenStart(line_map.string, bounds.start, bounds.end);
    if (tok_start >= bounds.end) return null;

    const tok = line_map.string[tok_start..bounds.end];
    if (isExplicitUrl(tok) or isBareWebHost(tok)) return null;

    const start_pin = line_map.map.get(tok_start) orelse return null;
    const end_pin = line_map.map.get(bounds.end - 1) orelse return null;
    return .{
        .start_idx = tok_start,
        .end_idx = bounds.end,
        .start_pin = start_pin,
        .end_pin = end_pin,
    };
}

const ContinuationSeg = struct {
    text: []const u8,
    end_pin: terminal.Pin,
    /// Map of pins for `text` bytes (owned by the line's StringMap) so we can
    /// tighten `end_pin` if trailing punctuation is stripped.
    line_map: terminal.StringMap,
    text_offset: usize,
};

fn extendAnchorDownward(
    alloc: Allocator,
    screen: *terminal.Screen,
    mouse_pin: terminal.Pin,
    expected_semantic: terminal.Cell.SemanticContent,
    anchor_line_sel: terminal.Selection,
    anchor_text: []const u8,
    anchor_start_pin: terminal.Pin,
    resolver: Resolver,
) !?Result {
    var segs: [max_wrap_lines - 1]ContinuationSeg = undefined;
    var seg_count: usize = 0;
    defer {
        for (segs[0..seg_count]) |seg| seg.line_map.deinit(alloc);
    }

    var prev_sel = anchor_line_sel;
    while (seg_count < max_wrap_lines - 1) {
        const next_sel = adjacentLogicalLine(screen, prev_sel, .down, expected_semantic) orelse break;
        const next_map = try screen.selectionStringMap(alloc, .{
            .sel = next_sel,
            .trim = false,
        });
        errdefer next_map.deinit(alloc);

        const next_bounds = trimmedSegmentForLine(next_map.string, true, true);
        if (next_bounds.start >= next_bounds.end) {
            next_map.deinit(alloc);
            break;
        }
        if (startsWithListMarker(next_map.string[next_bounds.start..next_bounds.end])) {
            next_map.deinit(alloc);
            break;
        }

        const tok_end = extractLeadingTokenEnd(next_map.string, next_bounds.start, next_bounds.end);
        if (tok_end <= next_bounds.start) {
            next_map.deinit(alloc);
            break;
        }

        const end_pin = next_map.map.get(tok_end - 1) orelse {
            next_map.deinit(alloc);
            break;
        };

        segs[seg_count] = .{
            .text = next_map.string[next_bounds.start..tok_end],
            .end_pin = end_pin,
            .line_map = next_map,
            .text_offset = next_bounds.start,
        };
        seg_count += 1;

        // If this line had additional non-path text after the leading token
        // (such as `(10.3s, 3.7 MB)`), the wrapped path cannot continue further.
        if (tok_end < next_bounds.end) break;
        prev_sel = next_sel;
    }

    if (seg_count == 0) return null;

    // Try longest multi-line combination first down to 1 continuation line.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);

    var n = seg_count;
    while (n >= 1) : (n -= 1) {
        const last_seg = segs[n - 1];
        const full_sel = terminal.Selection.init(anchor_start_pin, last_seg.end_pin, false);
        if (!full_sel.contains(screen, mouse_pin)) continue;

        // First try direct concatenation (standard mid-token hard wrap).
        buf.clearRetainingCapacity();
        try buf.appendSlice(alloc, anchor_text);
        for (segs[0..n]) |seg| try buf.appendSlice(alloc, seg.text);

        // Quick sanity filter: skip stat for plain bare words without `/` or `.`
        // (e.g. two prose words wrapped across lines).
        if (!looksPathLike(buf.items)) continue;

        if (try resolveWithPunctuationTrim(resolver, buf.items, last_seg)) |hit| {
            const sel = terminal.Selection.init(anchor_start_pin, hit.end_pin, false);
            if (sel.contains(screen, mouse_pin)) {
                return .{
                    .selection = sel,
                    .target = hit.path,
                };
            }
            alloc.free(hit.path);
        }

        // Second try: space-joined across line breaks (for paths with spaces
        // wrapped at a space boundary, e.g. `/Users/me/My\n    Documents/a.pdf`).
        buf.clearRetainingCapacity();
        try buf.appendSlice(alloc, anchor_text);
        for (segs[0..n]) |seg| {
            try buf.append(alloc, ' ');
            try buf.appendSlice(alloc, seg.text);
        }

        if (try resolveWithPunctuationTrim(resolver, buf.items, last_seg)) |hit| {
            const sel = terminal.Selection.init(anchor_start_pin, hit.end_pin, false);
            if (sel.contains(screen, mouse_pin)) {
                return .{
                    .selection = sel,
                    .target = hit.path,
                };
            }
            alloc.free(hit.path);
        }
    }

    return null;
}

const TrimmedHit = struct {
    path: []const u8,
    end_pin: terminal.Pin,
};

fn resolveWithPunctuationTrim(
    resolver: Resolver,
    candidate: []const u8,
    last_seg: ContinuationSeg,
) Allocator.Error!?TrimmedHit {
    if (try resolver.resolveSingle(candidate)) |abs| {
        return .{ .path = abs, .end_pin = last_seg.end_pin };
    }

    // Trim up to 3 trailing sentence/enclosing punctuation bytes from the final
    // segment (e.g. `r.mp4,` or `r.mp4.`) while tightening `end_pin` to match.
    var trimmed_len = candidate.len;
    var seg_len = last_seg.text.len;
    var trims: usize = 0;
    while (trims < 3 and seg_len > 1 and trimmed_len > 1) : (trims += 1) {
        const last_byte = candidate[trimmed_len - 1];
        if (!isTrimmableTrailingPunctuation(last_byte)) break;
        trimmed_len -= 1;
        seg_len -= 1;

        if (try resolver.resolveSingle(candidate[0..trimmed_len])) |abs| {
            const tightened_pin = last_seg.line_map.map.get(last_seg.text_offset + seg_len - 1) orelse last_seg.end_pin;
            return .{ .path = abs, .end_pin = tightened_pin };
        }
    }

    return null;
}

const StitchOpts = struct {
    join_with_space: bool,
    allow_urls: bool,
};

const StitchedString = struct {
    text: []u8,
    pins: []terminal.Pin,
    break_offsets: []usize,

    fn deinit(self: StitchedString, alloc: Allocator) void {
        alloc.free(self.text);
        alloc.free(self.pins);
        alloc.free(self.break_offsets);
    }

    fn crossesBreak(self: StitchedString, start: usize, end: usize) bool {
        for (self.break_offsets) |off| {
            if (off > start and off < end) return true;
        }
        return false;
    }
};

fn stitchStringMap(
    alloc: Allocator,
    strmap: terminal.StringMap,
    join_with_space: bool,
) Allocator.Error!StitchedString {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    var pins: std.ArrayList(terminal.Pin) = .empty;
    errdefer pins.deinit(alloc);
    var break_offsets: std.ArrayList(usize) = .empty;
    errdefer break_offsets.deinit(alloc);

    const raw = strmap.string;

    // Count total lines so we know first/middle/last trimming rules.
    var total_lines: usize = 1;
    for (raw) |b| {
        if (b == '\n') total_lines += 1;
    }

    var line_idx: usize = 0;
    var pos: usize = 0;
    var prev_non_empty = false;

    while (pos <= raw.len) : (line_idx += 1) {
        const nl = std.mem.indexOfScalarPos(u8, raw, pos, '\n') orelse raw.len;
        const line = raw[pos..nl];

        const seg = trimmedSegmentForLine(
            line,
            line_idx > 0,
            line_idx + 1 < total_lines,
        );

        if (seg.start < seg.end) {
            const abs_start = pos + seg.start;
            const abs_end = pos + seg.end;

            if (prev_non_empty) {
                try break_offsets.append(alloc, text.items.len);
                if (join_with_space) {
                    const space_pin = strmap.map.get(abs_start) orelse
                        (if (pins.items.len > 0) pins.items[pins.items.len - 1] else unreachable);
                    try text.append(alloc, ' ');
                    try pins.append(alloc, space_pin);
                }
            }

            var i = abs_start;
            while (i < abs_end) : (i += 1) {
                const pin = strmap.map.get(i) orelse continue;
                try text.append(alloc, raw[i]);
                try pins.append(alloc, pin);
            }
            prev_non_empty = true;
        } else if (prev_non_empty and nl < raw.len) {
            // Preserve blank lines as paragraph boundaries so separate
            // paragraphs inside a selection do not merge together.
            const nl_pin = strmap.map.get(nl) orelse
                (if (pins.items.len > 0) pins.items[pins.items.len - 1] else continue);
            try text.append(alloc, '\n');
            try pins.append(alloc, nl_pin);
            prev_non_empty = false;
        }

        if (nl == raw.len) break;
        pos = nl + 1;
    }

    return .{
        .text = try text.toOwnedSlice(alloc),
        .pins = try pins.toOwnedSlice(alloc),
        .break_offsets = try break_offsets.toOwnedSlice(alloc),
    };
}

fn matchSelectionStitched(
    alloc: Allocator,
    screen: *terminal.Screen,
    mouse_pin: terminal.Pin,
    strmap: terminal.StringMap,
    open_regexes: []const oni.Regex,
    resolver: Resolver,
    opts: StitchOpts,
) !?Result {
    const stitched = try stitchStringMap(alloc, strmap, opts.join_with_space);
    defer stitched.deinit(alloc);

    if (stitched.text.len == 0 or stitched.break_offsets.len == 0) return null;

    // 1. Run configured `.open` regexes on the stitched selection text.
    for (open_regexes) |regex| {
        var offset: usize = 0;
        while (offset < stitched.text.len) {
            const m = (try searchRegexBounded(regex, stitched.text[offset..])) orelse break;
            const m_start = offset + m.start;
            const m_end = offset + m.end;
            if (m_end <= offset) break;
            offset = m_end;

            // Only handle matches that actually crossed a hard line break;
            // single-line links inside a selection fall through to normal logic.
            if (!stitched.crossesBreak(m_start, m_end)) continue;

            const raw_sel = terminal.Selection.init(
                stitched.pins[m_start],
                stitched.pins[m_end - 1],
                false,
            );
            if (!raw_sel.contains(screen, mouse_pin)) continue;

            const matched = stitched.text[m_start..m_end];

            // Explicit URLs and bare web hosts (e.g. `https://...`, `www.`).
            if (isExplicitUrl(matched) or isBareWebHost(matched)) {
                if (!opts.allow_urls) continue;
                return .{
                    .selection = raw_sel,
                    .target = try alloc.dupe(u8, matched),
                };
            }

            // Local file path candidates: verify against disk and tighten the
            // end pin if trailing prose or punctuation was trimmed.
            if (try resolvePathCandidateWithLen(resolver, matched)) |resolved| {
                const tight_end = m_start + resolved.consumed_len;
                const tight_sel = terminal.Selection.init(
                    stitched.pins[m_start],
                    stitched.pins[tight_end - 1],
                    false,
                );
                if (tight_sel.contains(screen, mouse_pin)) {
                    return .{
                        .selection = tight_sel,
                        .target = resolved.path,
                    };
                }
                alloc.free(resolved.path);
            }

            // Scheme-less domain paths (e.g. `github.com/org/repo/pull/123`)
            // that macOS `UntrustedURL` upgrades to https://.
            if (opts.allow_urls and looksLikeDomainPath(matched)) {
                return .{
                    .selection = raw_sel,
                    .target = try alloc.dupe(u8, matched),
                };
            }
        }
    }

    // 2. Fallback: the entire trimmed stitched selection itself resolves to a
    // local file on disk (handles wrapped bare filenames without slashes, e.g.
    // `ios_mr0001234_demo_navba\n    r.mp4`).
    const full_seg = trimmedSegmentForLine(stitched.text, true, true);
    if (full_seg.start < full_seg.end and stitched.crossesBreak(full_seg.start, full_seg.end)) {
        const candidate = stitched.text[full_seg.start..full_seg.end];
        if (std.mem.indexOfScalar(u8, candidate, '\n') == null) {
            if (try resolvePathCandidateWithLen(resolver, candidate)) |resolved| {
                const tight_end = full_seg.start + resolved.consumed_len;
                const tight_sel = terminal.Selection.init(
                    stitched.pins[full_seg.start],
                    stitched.pins[tight_end - 1],
                    false,
                );
                if (tight_sel.contains(screen, mouse_pin)) {
                    return .{
                        .selection = tight_sel,
                        .target = resolved.path,
                    };
                }
                alloc.free(resolved.path);
            }
        }
    }

    return null;
}

const ResolvedWithLen = struct {
    path: []const u8,
    consumed_len: usize,
};

/// Resolves a path candidate by walking back space-separated tokens (and up to
/// 3 trailing punctuation bytes at each boundary), returning both the resolved
/// path and the exact byte length consumed from `candidate`.
fn resolvePathCandidateWithLen(
    resolver: Resolver,
    candidate: []const u8,
) Allocator.Error!?ResolvedWithLen {
    var end = candidate.len;
    while (end > 0) {
        const slice = candidate[0..end];
        if (try resolver.resolveSingle(slice)) |abs| {
            return .{ .path = abs, .consumed_len = end };
        }

        // Try trimming up to 3 trailing punctuation characters at this boundary.
        var p_end = end;
        var trims: usize = 0;
        while (trims < 3 and p_end > 1) : (trims += 1) {
            if (!isTrimmableTrailingPunctuation(slice[p_end - 1])) break;
            p_end -= 1;
            if (try resolver.resolveSingle(slice[0..p_end])) |abs| {
                return .{ .path = abs, .consumed_len = p_end };
            }
        }

        const next = prevTokenBoundary(candidate, end);
        if (next == end) break;
        end = next;
    }

    return null;
}

fn prevTokenBoundary(s: []const u8, end: usize) usize {
    var i = end;
    while (i > 0 and s[i - 1] == ' ') i -= 1;
    while (i > 0 and s[i - 1] != ' ') i -= 1;
    while (i > 0 and s[i - 1] == ' ') i -= 1;
    return i;
}

const RegexMatch = struct {
    start: usize,
    end: usize,
};

fn searchRegexBounded(regex_in: oni.Regex, haystack: []const u8) !?RegexMatch {
    if (haystack.len == 0) return null;
    var regex = regex_in;

    var match_param = try oni.MatchParam.init();
    defer match_param.deinit();
    try match_param.setRetryLimitInSearch(oni_search_retry_limit);

    var region = regex.searchWithParam(haystack, .{}, &match_param) catch |err| switch (err) {
        error.Mismatch,
        error.RetryLimitInMatchOver,
        error.RetryLimitInSearchOver,
        error.MatchStackLimitOver,
        error.SubexpCallLimitInSearchOver,
        => return null,
        else => return err,
    };
    defer region.deinit();

    const s: usize = @intCast(region.starts()[0]);
    const e: usize = @intCast(region.ends()[0]);
    if (e <= s) return null;
    return .{ .start = s, .end = e };
}

const Direction = enum { up, down };

/// Returns the adjacent hard-wrapped logical line (`selectLine`) immediately
/// above or below `line_sel`, respecting `expected_semantic` boundaries.
fn adjacentLogicalLine(
    screen: *const terminal.Screen,
    line_sel: terminal.Selection,
    dir: Direction,
    expected_semantic: terminal.Cell.SemanticContent,
) ?terminal.Selection {
    const raw_pin = switch (dir) {
        .up => line_sel.start().up(1),
        .down => line_sel.end().down(1),
    } orelse return null;

    const row = raw_pin.rowAndCell().row;
    const cells = raw_pin.node.page().getCells(row);
    if (cells.len == 0) return null;

    // Locate a real content cell on the adjacent row so semantic boundary
    // checks are not misled by blank indent cells or box borders.
    const target_x: usize = switch (dir) {
        .up => blk: {
            var idx = cells.len;
            while (idx > 0) {
                idx -= 1;
                const c = cells[idx];
                if (!c.hasText()) continue;
                const cp = c.codepoint();
                if (cp == 0 or cp == ' ' or cp == '\t' or isBorderCodepoint(cp)) continue;
                break :blk idx;
            }
            return null;
        },
        .down => blk: {
            for (cells, 0..) |c, idx| {
                if (!c.hasText()) continue;
                const cp = c.codepoint();
                if (cp == 0 or cp == ' ' or cp == '\t' or isLeftContinuationPrefix(cp)) continue;
                break :blk idx;
            }
            return null;
        },
    };

    if (cells[target_x].semantic_content != expected_semantic) return null;

    var anchor = raw_pin;
    anchor.x = @intCast(target_x);
    return screen.selectLine(.{
        .pin = anchor,
        .whitespace = null,
        .semantic_prompt_boundary = true,
    });
}

fn isTrimmableTrailingPunctuation(b: u8) bool {
    return switch (b) {
        '.', ',', ';', ':', '!', '?', ')', ']', '}', '>', '\'', '"', '`' => true,
        else => false,
    };
}

fn isTokenStopCodepoint(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\r', '\n',
        '`', '\'', '"',
        '(', ')', '[', ']', '{', '}', '<', '>',
        // Common CJK/fullwidth punctuation that often abuts paths without spaces.
        0x3001, // IDEOGRAPHIC COMMA
        0x3002, // IDEOGRAPHIC FULL STOP
        0x300A, // LEFT DOUBLE ANGLE BRACKET
        0x300B, // RIGHT DOUBLE ANGLE BRACKET
        0x300C, // LEFT CORNER BRACKET
        0x300D, // RIGHT CORNER BRACKET
        0x300E, // LEFT WHITE CORNER BRACKET
        0x300F, // RIGHT WHITE CORNER BRACKET
        0x3010, // LEFT BLACK LENTICULAR BRACKET
        0x3011, // RIGHT BLACK LENTICULAR BRACKET
        0xFF01, // FULLWIDTH EXCLAMATION MARK
        0xFF08, // FULLWIDTH LEFT PARENTHESIS
        0xFF09, // FULLWIDTH RIGHT PARENTHESIS
        0xFF0C, // FULLWIDTH COMMA
        0xFF1A, // FULLWIDTH COLON
        0xFF1B, // FULLWIDTH SEMICOLON
        0xFF1F, // FULLWIDTH QUESTION MARK
        => true,
        else => isBorderCodepoint(cp),
    };
}

/// Extracts the end byte offset of the first path-like token starting at `start`.
fn extractLeadingTokenEnd(s: []const u8, start: usize, end: usize) usize {
    var i = start;
    while (i < end) {
        const d = decodeFirstCodepoint(s[i..end]) orelse break;
        if (isTokenStopCodepoint(d.cp)) break;
        i += d.len;
    }
    return i;
}

/// Extracts the start byte offset of the last path-like token ending at `end`.
fn extractTrailingTokenStart(s: []const u8, start: usize, end: usize) usize {
    var i = end;
    while (i > start) {
        const d = decodeLastCodepoint(s[start..i]) orelse break;
        if (isTokenStopCodepoint(d.cp)) break;
        i -= d.len;
    }
    // Strip a leading label prefix like `label:/path` or `file:./path` when `:`
    // precedes a rooted path (`:/`, `:~`, `:.`).
    if (i < end) {
        if (std.mem.indexOfScalar(u8, s[i..end], ':')) |rel_colon| {
            const after = i + rel_colon + 1;
            if (after < end and (s[after] == '/' or s[after] == '~' or s[after] == '.')) {
                i = after;
            }
        }
    }
    return i;
}

fn startsWithListMarker(s: []const u8) bool {
    if (s.len == 0) return false;
    const first = decodeFirstCodepoint(s) orelse return false;
    switch (first.cp) {
        // Bullet symbols immediately indicate a new list item.
        0x2022, // •
        0x25E6, // ◦
        0x25AA, // ▪
        0x25B8, // ▸
        0x2192, // →
        => return true,
        // ASCII list markers only when followed by whitespace (so `-v2.mp4`
        // or `+1.txt` remain valid continuation fragments).
        '-', '*', '+' => return first.len < s.len and isAsciiSpace(s[first.len]),
        else => return false,
    }
}

fn looksPathLike(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "/.") != null;
}

pub fn isExplicitUrl(s: []const u8) bool {
    const schemes = [_][]const u8{
        "https://",
        "http://",
        "mailto:",
        "ftp://",
        "file:",
        "ssh://",
        "ssh:",
        "git://",
        "tel:",
        "magnet:",
        "ipfs://",
        "ipns://",
        "gemini://",
        "gopher://",
        "news:",
    };
    for (schemes) |scheme| {
        if (s.len > scheme.len and std.ascii.eqlIgnoreCase(s[0..scheme.len], scheme)) {
            return true;
        }
    }
    return false;
}

pub fn isBareWebHost(s: []const u8) bool {
    if (s.len > 4 and std.ascii.eqlIgnoreCase(s[0..4], "www.")) return true;
    if (s.len > 10 and std.ascii.eqlIgnoreCase(s[0..10], "localhost:")) return true;
    // Check IPv4:port prefix.
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return false;
    if (colon < 7 or colon > 15 or colon + 1 >= s.len) return false;
    var dots: usize = 0;
    for (s[0..colon]) |c| {
        if (c == '.') {
            dots += 1;
        } else if (!std.ascii.isDigit(c)) {
            return false;
        }
    }
    return dots == 3 and std.ascii.isDigit(s[colon + 1]);
}

fn looksLikeDomainPath(s: []const u8) bool {
    if (s.len == 0) return false;
    if (s[0] == '/' or s[0] == '.' or s[0] == '~' or s[0] == '$') return false;
    const slash = std.mem.indexOfScalar(u8, s, '/') orelse return false;
    if (slash < 4) return false;
    const host = s[0..slash];
    const last_dot = std.mem.lastIndexOfScalar(u8, host, '.') orelse return false;
    const tld = host[last_dot + 1 ..];
    if (tld.len < 2 or tld.len > 24) return false;
    for (tld) |c| {
        if (!std.ascii.isAlphabetic(c)) return false;
    }
    return true;
}

const DecodedCp = struct {
    cp: u21,
    len: usize,
};

fn decodeFirstCodepoint(s: []const u8) ?DecodedCp {
    if (s.len == 0) return null;
    const len = std.unicode.utf8ByteSequenceLength(s[0]) catch return .{ .cp = s[0], .len = 1 };
    if (len > s.len) return .{ .cp = s[0], .len = 1 };
    const cp = std.unicode.utf8Decode(s[0..len]) catch return .{ .cp = s[0], .len = 1 };
    return .{ .cp = cp, .len = len };
}

fn decodeLastCodepoint(s: []const u8) ?DecodedCp {
    if (s.len == 0) return null;
    var i = s.len - 1;
    var back: usize = 0;
    while (i > 0 and back < 3 and (s[i] & 0xC0) == 0x80) : (back += 1) {
        i -= 1;
    }
    const seq = s[i..];
    const len = std.unicode.utf8ByteSequenceLength(seq[0]) catch return .{ .cp = s[s.len - 1], .len = 1 };
    if (len != seq.len) return .{ .cp = s[s.len - 1], .len = 1 };
    const cp = std.unicode.utf8Decode(seq) catch return .{ .cp = s[s.len - 1], .len = 1 };
    return .{ .cp = cp, .len = len };
}

// ============================================================================
// Unit Tests
// ============================================================================

const MockResolver = struct {
    alloc: Allocator,
    existing: []const []const u8,
    stat_calls: usize = 0,

    fn resolver(self: *MockResolver) Resolver {
        return .{
            .ctx = self,
            .resolve_single_fn = resolveFn,
        };
    }

    fn resolveFn(ctx: *anyopaque, candidate: []const u8) Allocator.Error!?[]const u8 {
        const self: *MockResolver = @ptrCast(@alignCast(ctx));
        self.stat_calls += 1;
        for (self.existing) |item| {
            if (std.mem.eql(u8, candidate, item)) {
                return try self.alloc.dupe(u8, item);
            }
        }
        return null;
    }
};

fn initTestRegex() !oni.Regex {
    try oni.testing.ensureInit();
    return try oni.Regex.init(
        configpkg.url.regex,
        .{},
        oni.Encoding.utf8,
        oni.Syntax.default,
        null,
    );
}

test "trimmedSegmentForLine strips continuation indent and box borders" {
    const testing = std.testing;

    const s1 = trimmedSegmentForLine("    r.mp4 (10.3s)", true, false);
    try testing.expectEqualStrings("r.mp4 (10.3s)", "    r.mp4 (10.3s)"[s1.start..s1.end]);

    const s2 = trimmedSegmentForLine("│   r.mp4   │", true, true);
    try testing.expectEqualStrings("r.mp4", "│   r.mp4   │"[s2.start..s2.end]);

    const s3 = trimmedSegmentForLine("  /Users/me/foo_navba   ", false, true);
    try testing.expectEqualStrings("  /Users/me/foo_navba", "  /Users/me/foo_navba   "[s3.start..s3.end]);
}

test "cursorWrappedFileLinkAtPin stitches indented hard-wrapped path from both line 1 and line 2" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var re = try initTestRegex();
    defer re.deinit();
    const regexes = [_]oni.Regex{re};

    var screen = try terminal.Screen.init(testing.io, alloc, .{
        .cols = 130,
        .rows = 10,
        .max_scrollback_bytes = 0,
    });
    defer screen.deinit();

    // Matches the exact screenshot scenario: TUI wraps at ~100 cols inside a
    // wider 130-col terminal with 4-space continuation indent.
    try screen.testWriteString(
        "  • 验证录屏: /Users/dev/Projects/Work/sample-workspace/.temp/dual_verify/ios_run/ios_mr0001234_demo_navba\r\n" ++
            "    r.mp4 (10.3s, 3.7 MB)",
    );

    const expected = "/Users/dev/Projects/Work/sample-workspace/.temp/dual_verify/ios_run/ios_mr0001234_demo_navbar.mp4";
    var mock: MockResolver = .{
        .alloc = alloc,
        .existing = &.{expected},
    };

    // Hover on row 0 inside the path prefix.
    const pin_row0 = screen.pages.pin(.{ .active = .{ .x = 30, .y = 0 } }).?;
    const res0 = (try cursorWrappedFileLinkAtPin(alloc, &screen, pin_row0, &regexes, mock.resolver())).?;
    defer res0.deinit(alloc);
    try testing.expectEqualStrings(expected, res0.target);
    try testing.expectEqual(@as(usize, 0), res0.selection.start().y);
    try testing.expectEqual(@as(usize, 1), res0.selection.end().y);
    try testing.expectEqual(@as(usize, 8), res0.selection.end().x); // '4' in "    r.mp4"

    // Hover on row 1 inside `r.mp4`.
    const pin_row1 = screen.pages.pin(.{ .active = .{ .x = 6, .y = 1 } }).?;
    const res1 = (try cursorWrappedFileLinkAtPin(alloc, &screen, pin_row1, &regexes, mock.resolver())).?;
    defer res1.deinit(alloc);
    try testing.expectEqualStrings(expected, res1.target);
    try testing.expectEqual(@as(usize, 0), res1.selection.start().y);
    try testing.expectEqual(@as(usize, 1), res1.selection.end().y);

    // Hovering mid-line prose `(10.3s, 3.7 MB)` on row 1 must bail out with 0 stat calls.
    mock.stat_calls = 0;
    const pin_prose = screen.pages.pin(.{ .active = .{ .x = 12, .y = 1 } }).?;
    const res_prose = try cursorWrappedFileLinkAtPin(alloc, &screen, pin_prose, &regexes, mock.resolver());
    try testing.expectEqual(@as(?Result, null), res_prose);
    try testing.expectEqual(@as(usize, 0), mock.stat_calls);
}

test "cursorWrappedFileLinkAtPin supports 3-line wrapped paths and TUI box borders" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var re = try initTestRegex();
    defer re.deinit();
    const regexes = [_]oni.Regex{re};

    var screen = try terminal.Screen.init(testing.io, alloc, .{
        .cols = 60,
        .rows = 10,
        .max_scrollback_bytes = 0,
    });
    defer screen.deinit();

    try screen.testWriteString(
        "│ /Users/me/very/long/dir_ │\r\n" ++
            "│ name/sub_folder_segment_ │\r\n" ++
            "│ final_video.mp4, done    │",
    );

    const expected = "/Users/me/very/long/dir_name/sub_folder_segment_final_video.mp4";
    var mock: MockResolver = .{
        .alloc = alloc,
        .existing = &.{expected},
    };

    // Hover on the third line (`final_video.mp4`).
    const pin_row2 = screen.pages.pin(.{ .active = .{ .x = 5, .y = 2 } }).?;
    const res = (try cursorWrappedFileLinkAtPin(alloc, &screen, pin_row2, &regexes, mock.resolver())).?;
    defer res.deinit(alloc);
    try testing.expectEqualStrings(expected, res.target);
    try testing.expectEqual(@as(usize, 0), res.selection.start().y);
    try testing.expectEqual(@as(usize, 2), res.selection.end().y);
}

test "cursorWrappedFileLinkAtPin supports bare relative paths wrapped before extension" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var re = try initTestRegex();
    defer re.deinit();
    const regexes = [_]oni.Regex{re};

    var screen = try terminal.Screen.init(testing.io, alloc, .{
        .cols = 60,
        .rows = 10,
        .max_scrollback_bytes = 0,
    });
    defer screen.deinit();

    try screen.testWriteString(
        "  Modified App/src/Surf\r\n" ++
            "    ace.zig (12 lines)",
    );

    const expected = "App/src/Surface.zig";
    var mock: MockResolver = .{
        .alloc = alloc,
        .existing = &.{expected},
    };

    const pin_row0 = screen.pages.pin(.{ .active = .{ .x = 15, .y = 0 } }).?;
    const res = (try cursorWrappedFileLinkAtPin(alloc, &screen, pin_row0, &regexes, mock.resolver())).?;
    defer res.deinit(alloc);
    try testing.expectEqualStrings(expected, res.target);
}

test "cursorWrappedFileLinkAtPin never stitches URLs when unselected" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var re = try initTestRegex();
    defer re.deinit();
    const regexes = [_]oni.Regex{re};

    var screen = try terminal.Screen.init(testing.io, alloc, .{
        .cols = 60,
        .rows = 10,
        .max_scrollback_bytes = 0,
    });
    defer screen.deinit();

    try screen.testWriteString(
        "  See https://example.com/docs/gui\r\n" ++
            "    de and follow steps",
    );

    var mock: MockResolver = .{
        .alloc = alloc,
        .existing = &.{},
    };

    const pin = screen.pages.pin(.{ .active = .{ .x = 10, .y = 0 } }).?;
    const res = try cursorWrappedFileLinkAtPin(alloc, &screen, pin, &regexes, mock.resolver());
    try testing.expectEqual(@as(?Result, null), res);
    try testing.expectEqual(@as(usize, 0), mock.stat_calls);
}

test "selectionWrappedLinkAtPin stitches wrapped URLs and paths only inside active selection" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var re = try initTestRegex();
    defer re.deinit();
    const regexes = [_]oni.Regex{re};

    var screen = try terminal.Screen.init(testing.io, alloc, .{
        .cols = 80,
        .rows = 10,
        .max_scrollback_bytes = 0,
    });
    defer screen.deinit();

    try screen.testWriteString(
        "  • Link: https://github.com/org/repo/pull/12345/fi\r\n" ++
            "    les#diff-abcdef123 (ready)",
    );

    var mock: MockResolver = .{
        .alloc = alloc,
        .existing = &.{},
    };

    const hover_pin = screen.pages.pin(.{ .active = .{ .x = 20, .y = 0 } }).?;

    // Without an active selection, returns null.
    try testing.expectEqual(
        @as(?Result, null),
        try selectionWrappedLinkAtPin(alloc, &screen, hover_pin, &regexes, mock.resolver()),
    );

    // Dragged selection across both lines enables wrapped URL stitching.
    const sel_start = screen.pages.pin(.{ .active = .{ .x = 10, .y = 0 } }).?;
    const sel_end = screen.pages.pin(.{ .active = .{ .x = 21, .y = 1 } }).?;
    try screen.select(terminal.Selection.init(sel_start, sel_end, false));

    const res = (try selectionWrappedLinkAtPin(alloc, &screen, hover_pin, &regexes, mock.resolver())).?;
    defer res.deinit(alloc);
    try testing.expectEqualStrings(
        "https://github.com/org/repo/pull/12345/files#diff-abcdef123",
        res.target,
    );

    // Also works when hovering the continuation on row 1.
    const hover_row1 = screen.pages.pin(.{ .active = .{ .x = 8, .y = 1 } }).?;
    const res_row1 = (try selectionWrappedLinkAtPin(alloc, &screen, hover_row1, &regexes, mock.resolver())).?;
    defer res_row1.deinit(alloc);
    try testing.expectEqualStrings(
        "https://github.com/org/repo/pull/12345/files#diff-abcdef123",
        res_row1.target,
    );
}

test "selectionWrappedLinkAtPin stitches space-wrapped local paths and ignores blank-line paragraphs" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var re = try initTestRegex();
    defer re.deinit();
    const regexes = [_]oni.Regex{re};

    var screen = try terminal.Screen.init(testing.io, alloc, .{
        .cols = 80,
        .rows = 10,
        .max_scrollback_bytes = 0,
    });
    defer screen.deinit();

    try screen.testWriteString(
        "  /Users/me/My\r\n" ++
            "    Documents/report.pdf\r\n" ++
            "\r\n" ++
            "  unrelated.txt",
    );

    const expected = "/Users/me/My Documents/report.pdf";
    var mock: MockResolver = .{
        .alloc = alloc,
        .existing = &.{expected},
    };

    const sel_start = screen.pages.pin(.{ .active = .{ .x = 2, .y = 0 } }).?;
    const sel_end = screen.pages.pin(.{ .active = .{ .x = 14, .y = 3 } }).?;
    try screen.select(terminal.Selection.init(sel_start, sel_end, false));

    const hover_pin = screen.pages.pin(.{ .active = .{ .x = 10, .y = 1 } }).?;
    const res = (try selectionWrappedLinkAtPin(alloc, &screen, hover_pin, &regexes, mock.resolver())).?;
    defer res.deinit(alloc);
    try testing.expectEqualStrings(expected, res.target);
    try testing.expectEqual(@as(usize, 0), res.selection.start().y);
    try testing.expectEqual(@as(usize, 1), res.selection.end().y);
}

test "wrapped_link guards against list markers, semantic boundaries, and oversized selections" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var re = try initTestRegex();
    defer re.deinit();
    const regexes = [_]oni.Regex{re};

    // 1. List marker on row 1 must not be treated as a path continuation.
    {
        var screen = try terminal.Screen.init(testing.io, alloc, .{
            .cols = 60,
            .rows = 6,
            .max_scrollback_bytes = 0,
        });
        defer screen.deinit();

        try screen.testWriteString(
            "  /tmp/dir\r\n" ++
                "  - next_item.txt",
        );

        var mock: MockResolver = .{
            .alloc = alloc,
            .existing = &.{"/tmp/dir-next_item.txt"},
        };
        const pin = screen.pages.pin(.{ .active = .{ .x = 5, .y = 0 } }).?;
        try testing.expectEqual(
            @as(?Result, null),
            try cursorWrappedFileLinkAtPin(alloc, &screen, pin, &regexes, mock.resolver()),
        );
        try testing.expectEqual(@as(usize, 0), mock.stat_calls);
    }

    // 2. Semantic prompt boundary between row 0 and row 1 must stop stitching.
    {
        var screen = try terminal.Screen.init(testing.io, alloc, .{
            .cols = 60,
            .rows = 6,
            .max_scrollback_bytes = 0,
        });
        defer screen.deinit();

        screen.cursor.semantic_content = .prompt;
        try screen.testWriteString("  /tmp/foo");
        screen.cursor.semantic_content = .output;
        try screen.testWriteString("\r\n  bar.txt");

        var mock: MockResolver = .{
            .alloc = alloc,
            .existing = &.{"/tmp/foobar.txt"},
        };
        const pin = screen.pages.pin(.{ .active = .{ .x = 5, .y = 0 } }).?;
        try testing.expectEqual(
            @as(?Result, null),
            try cursorWrappedFileLinkAtPin(alloc, &screen, pin, &regexes, mock.resolver()),
        );
        try testing.expectEqual(@as(usize, 0), mock.stat_calls);
    }

    // 3. Oversized selection (> max_selection_rows) bails out in O(1) with 0 stat calls.
    {
        var screen = try terminal.Screen.init(testing.io, alloc, .{
            .cols = 60,
            .rows = 20,
            .max_scrollback_bytes = 0,
        });
        defer screen.deinit();

        try screen.testWriteString("https://example.com/a\r\n  b\r\n");
        for (0..14) |_| try screen.testWriteString("line\r\n");

        const sel_start = screen.pages.pin(.{ .active = .{ .x = 0, .y = 0 } }).?;
        const sel_end = screen.pages.pin(.{ .active = .{ .x = 3, .y = 15 } }).?;
        try screen.select(terminal.Selection.init(sel_start, sel_end, false));

        var mock: MockResolver = .{
            .alloc = alloc,
            .existing = &.{},
        };
        const pin = screen.pages.pin(.{ .active = .{ .x = 5, .y = 0 } }).?;
        try testing.expectEqual(
            @as(?Result, null),
            try selectionWrappedLinkAtPin(alloc, &screen, pin, &regexes, mock.resolver()),
        );
        try testing.expectEqual(@as(usize, 0), mock.stat_calls);
    }
}

test "wrapped_link prefers longer wrapped file over existing directory prefix and trims trailing punctuation" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var re = try initTestRegex();
    defer re.deinit();
    const regexes = [_]oni.Regex{re};

    var screen = try terminal.Screen.init(testing.io, alloc, .{
        .cols = 60,
        .rows = 6,
        .max_scrollback_bytes = 0,
    });
    defer screen.deinit();

    try screen.testWriteString(
        "  See (/Users/me/demo\r\n" ++
            "    _clip.mp4), thanks",
    );

    var mock: MockResolver = .{
        .alloc = alloc,
        .existing = &.{ "/Users/me/demo", "/Users/me/demo_clip.mp4" },
    };

    const pin = screen.pages.pin(.{ .active = .{ .x = 12, .y = 0 } }).?;
    const res = (try cursorWrappedFileLinkAtPin(alloc, &screen, pin, &regexes, mock.resolver())).?;
    defer res.deinit(alloc);
    try testing.expectEqualStrings("/Users/me/demo_clip.mp4", res.target);
    // Selection end must stop at '4', excluding `),`.
    try testing.expectEqual(@as(usize, 1), res.selection.end().y);
    try testing.expectEqual(@as(usize, 12), res.selection.end().x);
}
