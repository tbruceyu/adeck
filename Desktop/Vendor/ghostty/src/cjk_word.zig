//! CJK word segmentation and cursor-navigation helpers.
//!
//! Uses macOS CoreFoundation's `CFStringTokenizer` (ICU/NaturalLanguage word
//! boundary dictionary) on Darwin so double-click word selection and Option-key
//! word navigation/deletion respect Chinese/Japanese word boundaries instead of
//! treating an entire CJK run as one monolithic token.

const std = @import("std");
const builtin = @import("builtin");
const word_range = @import("terminal/word_range.zig");
const macos = if (builtin.target.os.tag == .macos) @import("macos") else struct {};

pub const WordRange = word_range.WordRange;

/// Maximum number of codepoints tokenized in a single stack-allocated pass.
pub const max_codepoints: usize = 1024;
const max_utf16_units: usize = max_codepoints * 2;

/// Returns true if `cp` is a CJK ideograph or Kana character that is written
/// without inter-word spaces and benefits from linguistic word segmentation.
pub fn isCjkIdeograph(cp: u21) bool {
    return switch (cp) {
        // CJK Unified Ideographs Extension A
        0x3400...0x4DBF,
        // CJK Unified Ideographs
        0x4E00...0x9FFF,
        // CJK Compatibility Ideographs
        0xF900...0xFAFF,
        // CJK Unified Ideographs Extensions B..I
        0x20000...0x323AF,
        // Hiragana & Katakana
        0x3040...0x30FF,
        0x31F0...0x31FF,
        // Bopomofo
        0x3100...0x312F,
        0x31A0...0x31BF,
        => true,
        else => false,
    };
}

/// Returns true if `cp` is CJK or full-width punctuation that shells and
/// default ASCII word-boundary tables fail to treat as a word delimiter.
pub fn isCjkPunctuation(cp: u21) bool {
    return switch (cp) {
        // CJK Symbols and Punctuation (ideographic space, 、, 。, 《》, 「」, 【】...)
        0x3000...0x303F,
        // Full-width ASCII punctuation variants (！，．：；？（）［］｛｝～...)
        0xFF01...0xFF0F,
        0xFF1A...0xFF20,
        0xFF3B...0xFF40,
        0xFF5B...0xFF65,
        // CJK Vertical / Small / Compatibility punctuation forms
        0xFE10...0xFE1F,
        0xFE30...0xFE6B,
        // Common Chinese typographic punctuation (em dash, curly quotes, ellipsis, middle dot)
        0x00B7,
        0x2014,
        0x2018...0x201D,
        0x2026,
        => true,
        else => false,
    };
}

/// Returns true if `cp` is either a CJK ideograph/kana or CJK punctuation.
pub fn isCjkCodepoint(cp: u21) bool {
    return isCjkIdeograph(cp) or isCjkPunctuation(cp);
}

/// Returns true if `cp` is a Unicode box-drawing character (typically TUI chrome).
pub fn isBoxDrawing(cp: u21) bool {
    return cp >= 0x2500 and cp <= 0x257F;
}

/// Returns true if `cp` is whitespace or punctuation (non-word separator).
pub fn isSeparatorCodepoint(cp: u21) bool {
    if (isCjkPunctuation(cp)) return true;
    return switch (cp) {
        // ASCII control + space
        0x0000...0x0020,
        // ASCII punctuation (keeping '_' 0x5F as a word character)
        0x0021...0x002F,
        0x003A...0x0040,
        0x005B...0x005E,
        0x0060,
        0x007B...0x007F,
        // Common Unicode spaces & zero-width spaces
        0x00A0,
        0x2000...0x200B,
        // Box drawing / prompt symbols commonly bordering input
        0x2500...0x257F,
        => true,
        else => false,
    };
}

/// Returns true if `cp` is an ASCII shell delimiter (whitespace or punctuation
/// that shells already split words on, excluding `_`).
fn isAsciiDelimiter(cp: u21) bool {
    return switch (cp) {
        0x0000...0x0020,
        0x0021...0x002F,
        0x003A...0x0040,
        0x005B...0x005E,
        0x0060,
        0x007B...0x007F,
        => true,
        else => false,
    };
}

fn containsCjk(codepoints: []const u21) bool {
    for (codepoints) |cp| {
        if (isCjkCodepoint(cp)) return true;
    }
    return false;
}

fn isSeparatorSlice(codepoints: []const u21) bool {
    for (codepoints) |cp| {
        if (!isSeparatorCodepoint(cp)) return false;
    }
    return true;
}

/// `Screen.WordSegmenter` implementation for double-click and QuickLook word
/// selection. Returns null immediately when the run contains no CJK codepoints
/// so default `selection-word-chars` behavior for Latin/ASCII text is untouched.
pub fn segmentWord(
    codepoints: []const u21,
    index: usize,
) ?WordRange {
    if (codepoints.len == 0 or index >= codepoints.len) return null;
    if (!containsCjk(codepoints)) return null;

    if (comptime builtin.target.os.tag == .macos) {
        return segmentWordMacos(codepoints, index);
    }

    return segmentWordFallback(codepoints, index);
}

/// Compute the number of caret steps to move left for a CJK-aware backward word
/// jump (`Option+B`, `Option+Left`, `Option+Backspace`).
///
/// Returns null when the word target to the left of `caret` does not involve
/// CJK text or CJK punctuation, allowing the terminal's normal key encoding
/// (shell/app native word jump) to handle English/ASCII/code without change.
pub fn backwardWordDistance(
    codepoints: []const u21,
    caret: usize,
) ?usize {
    if (caret == 0 or caret > codepoints.len) return null;
    if (!shouldUseCjkBackward(codepoints, caret)) return null;

    if (comptime builtin.target.os.tag == .macos) {
        return backwardWordDistanceMacos(codepoints, caret);
    }

    return backwardWordDistanceFallback(codepoints, caret);
}

/// Compute the number of caret steps to move right for a CJK-aware forward word
/// jump (`Option+F`, `Option+Right`, `Option+D`).
///
/// Returns null when the word target to the right of `caret` does not involve
/// CJK text or CJK punctuation, preserving native shell/app word navigation.
pub fn forwardWordDistance(
    codepoints: []const u21,
    caret: usize,
) ?usize {
    if (caret >= codepoints.len) return null;
    if (!shouldUseCjkForward(codepoints, caret)) return null;

    if (comptime builtin.target.os.tag == .macos) {
        return forwardWordDistanceMacos(codepoints, caret);
    }

    return forwardWordDistanceFallback(codepoints, caret);
}

/// Check whether moving backward from `caret` encounters CJK punctuation or a
/// contiguous non-ASCII-delimiter run containing any CJK character.
fn shouldUseCjkBackward(codepoints: []const u21, caret: usize) bool {
    var i = caret;
    var saw_cjk_sep = false;

    // Skip separators immediately preceding the caret.
    while (i > 0 and isSeparatorCodepoint(codepoints[i - 1])) {
        if (isCjkPunctuation(codepoints[i - 1])) saw_cjk_sep = true;
        i -= 1;
    }

    if (saw_cjk_sep) return true;
    if (i == 0) return false;

    // Inspect the contiguous non-ASCII-delimiter shell run ending at `i`.
    // For example, in "Code的Option|", the run is "Code的Option" which
    // contains '的', so we intercept rather than letting the shell jump over
    // the entire mixed run.
    var j = i;
    while (j > 0 and !isAsciiDelimiter(codepoints[j - 1])) {
        if (isCjkCodepoint(codepoints[j - 1])) return true;
        j -= 1;
    }

    return false;
}

/// Check whether moving forward from `caret` encounters CJK punctuation or a
/// contiguous non-ASCII-delimiter run containing any CJK character.
fn shouldUseCjkForward(codepoints: []const u21, caret: usize) bool {
    var i = caret;
    var saw_cjk_sep = false;

    // Skip separators starting at the caret.
    while (i < codepoints.len and isSeparatorCodepoint(codepoints[i])) {
        if (isCjkPunctuation(codepoints[i])) saw_cjk_sep = true;
        i += 1;
    }

    if (saw_cjk_sep) return true;
    if (i >= codepoints.len) return false;

    // Inspect the contiguous non-ASCII-delimiter shell run starting at `i`.
    var j = i;
    while (j < codepoints.len and !isAsciiDelimiter(codepoints[j])) {
        if (isCjkCodepoint(codepoints[j])) return true;
        j += 1;
    }

    return false;
}

// ---------------------------------------------------------------------------
// macOS CoreFoundation CFStringTokenizer backend
// ---------------------------------------------------------------------------

const Utf16Buffer = struct {
    units: [max_utf16_units]u16 = undefined,
    /// Maps codepoint index `i` (0..char_count) to its starting UTF-16 offset.
    char_to_utf16: [max_codepoints + 1]usize = undefined,
    utf16_len: usize = 0,
    char_count: usize = 0,

    fn encode(codepoints: []const u21) Utf16Buffer {
        var buf: Utf16Buffer = .{};
        const n = @min(codepoints.len, max_codepoints);
        buf.char_count = n;
        var u: usize = 0;
        for (codepoints[0..n], 0..) |cp, i| {
            buf.char_to_utf16[i] = u;
            if (cp <= 0xFFFF) {
                buf.units[u] = @intCast(cp);
                u += 1;
            } else if (cp <= 0x10FFFF) {
                const val = cp - 0x10000;
                buf.units[u] = @intCast(0xD800 + (val >> 10));
                buf.units[u + 1] = @intCast(0xDC00 + (val & 0x3FF));
                u += 2;
            } else {
                buf.units[u] = 0xFFFD;
                u += 1;
            }
        }
        buf.char_to_utf16[n] = u;
        buf.utf16_len = u;
        return buf;
    }

    /// Map a UTF-16 start offset to the containing codepoint index.
    fn utf16StartToChar(self: *const Utf16Buffer, utf16_pos: usize) usize {
        var lo: usize = 0;
        var hi: usize = self.char_count;
        while (lo < hi) {
            const mid = lo + (hi - lo + 1) / 2;
            if (self.char_to_utf16[mid] <= utf16_pos) {
                lo = mid;
            } else {
                hi = mid - 1;
            }
        }
        return lo;
    }

    /// Map a UTF-16 end offset to the exclusive codepoint end index.
    fn utf16EndToChar(self: *const Utf16Buffer, utf16_end: usize) usize {
        var lo: usize = 0;
        var hi: usize = self.char_count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.char_to_utf16[mid] < utf16_end) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }
};

fn tokenRangeAtMacos(
    tok: macos.foundation.c.CFStringTokenizerRef,
    buf: *const Utf16Buffer,
    char_idx: usize,
) ?WordRange {
    const c = macos.foundation.c;
    const utf16_idx = buf.char_to_utf16[char_idx];
    const token_type = c.CFStringTokenizerGoToTokenAtIndex(tok, @intCast(utf16_idx));
    if (token_type == c.kCFStringTokenizerTokenNone) return null;

    const r = c.CFStringTokenizerGetCurrentTokenRange(tok);
    if (r.location == c.kCFNotFound or r.location < 0 or r.length <= 0) return null;

    const u_start: usize = @intCast(r.location);
    const u_end: usize = u_start + @as(usize, @intCast(r.length));
    const start = buf.utf16StartToChar(u_start);
    const end = @min(buf.char_count, @max(start + 1, buf.utf16EndToChar(u_end)));
    return .{ .start = start, .end = end };
}

fn segmentWordMacos(
    codepoints: []const u21,
    index: usize,
) ?WordRange {
    if (codepoints.len > max_codepoints) return null;

    const c = macos.foundation.c;
    const buf = Utf16Buffer.encode(codepoints);
    if (buf.utf16_len == 0) return null;

    const cf_str = macos.foundation.String.createWithCharactersNoCopy(
        buf.units[0..buf.utf16_len],
    ) catch return null;
    defer cf_str.release();

    const tok = c.CFStringTokenizerCreate(
        null,
        @ptrCast(cf_str),
        .{ .location = 0, .length = @intCast(buf.utf16_len) },
        c.kCFStringTokenizerUnitWordBoundary,
        null,
    ) orelse return null;
    defer c.CFRelease(tok);

    return tokenRangeAtMacos(tok, &buf, index);
}

fn backwardWordDistanceMacos(
    codepoints: []const u21,
    caret: usize,
) ?usize {
    const c = macos.foundation.c;

    // Window around `caret` if the input exceeds `max_codepoints`.
    const win_start: usize = if (caret > max_codepoints / 2)
        caret - max_codepoints / 2
    else
        0;
    const win_end: usize = @min(codepoints.len, win_start + max_codepoints);
    const slice = codepoints[win_start..win_end];
    const rel_caret = caret - win_start;

    const buf = Utf16Buffer.encode(slice);
    if (buf.utf16_len == 0 or rel_caret == 0) return null;

    const cf_str = macos.foundation.String.createWithCharactersNoCopy(
        buf.units[0..buf.utf16_len],
    ) catch return null;
    defer cf_str.release();

    const tok = c.CFStringTokenizerCreate(
        null,
        @ptrCast(cf_str),
        .{ .location = 0, .length = @intCast(buf.utf16_len) },
        c.kCFStringTokenizerUnitWordBoundary,
        null,
    ) orelse return null;
    defer c.CFRelease(tok);

    var cur = rel_caret;
    while (cur > 0) {
        const range: WordRange = tokenRangeAtMacos(tok, &buf, cur - 1) orelse .{
            .start = cur - 1,
            .end = cur,
        };
        const next_cur = if (range.start < cur) range.start else cur - 1;
        const tok_slice = slice[next_cur..cur];
        cur = next_cur;

        // Stop once we have crossed a real word token.
        if (!isSeparatorSlice(tok_slice)) break;
    }

    const dist = rel_caret - cur;
    return if (dist > 0) dist else null;
}

fn forwardWordDistanceMacos(
    codepoints: []const u21,
    caret: usize,
) ?usize {
    const c = macos.foundation.c;

    // Include a small lookbehind before `caret` so the tokenizer has context
    // when `caret` is in the middle of a multi-character CJK word.
    const lookbehind: usize = 64;
    const win_start: usize = if (caret > lookbehind) caret - lookbehind else 0;
    const win_end: usize = @min(codepoints.len, win_start + max_codepoints);
    const slice = codepoints[win_start..win_end];
    const rel_caret = caret - win_start;

    const buf = Utf16Buffer.encode(slice);
    if (buf.utf16_len == 0 or rel_caret >= slice.len) return null;

    const cf_str = macos.foundation.String.createWithCharactersNoCopy(
        buf.units[0..buf.utf16_len],
    ) catch return null;
    defer cf_str.release();

    const tok = c.CFStringTokenizerCreate(
        null,
        @ptrCast(cf_str),
        .{ .location = 0, .length = @intCast(buf.utf16_len) },
        c.kCFStringTokenizerUnitWordBoundary,
        null,
    ) orelse return null;
    defer c.CFRelease(tok);

    var cur = rel_caret;
    while (cur < slice.len) {
        const range: WordRange = tokenRangeAtMacos(tok, &buf, cur) orelse .{
            .start = cur,
            .end = cur + 1,
        };
        const next_cur = if (range.end > cur) range.end else cur + 1;
        const tok_slice = slice[cur..next_cur];
        cur = next_cur;

        // Stop once we have crossed a real word token.
        if (!isSeparatorSlice(tok_slice)) break;
    }

    const dist = cur - rel_caret;
    return if (dist > 0) dist else null;
}

// ---------------------------------------------------------------------------
// Portable non-macOS fallback (script / punctuation class boundaries)
// ---------------------------------------------------------------------------

const CharClass = enum { separator, cjk, other };

fn classifyFallback(cp: u21) CharClass {
    if (isSeparatorCodepoint(cp)) return .separator;
    if (isCjkIdeograph(cp)) return .cjk;
    return .other;
}

fn segmentWordFallback(
    codepoints: []const u21,
    index: usize,
) ?WordRange {
    const cls = classifyFallback(codepoints[index]);
    if (cls == .separator) {
        return .{ .start = index, .end = index + 1 };
    }
    var start = index;
    while (start > 0 and classifyFallback(codepoints[start - 1]) == cls) {
        start -= 1;
    }
    var end = index + 1;
    while (end < codepoints.len and classifyFallback(codepoints[end]) == cls) {
        end += 1;
    }
    return .{ .start = start, .end = end };
}

fn backwardWordDistanceFallback(
    codepoints: []const u21,
    caret: usize,
) ?usize {
    var cur = caret;
    while (cur > 0 and isSeparatorCodepoint(codepoints[cur - 1])) {
        cur -= 1;
    }
    if (cur > 0) {
        const cls = classifyFallback(codepoints[cur - 1]);
        while (cur > 0 and classifyFallback(codepoints[cur - 1]) == cls) {
            cur -= 1;
        }
    }
    const dist = caret - cur;
    return if (dist > 0) dist else null;
}

fn forwardWordDistanceFallback(
    codepoints: []const u21,
    caret: usize,
) ?usize {
    var cur = caret;
    while (cur < codepoints.len and isSeparatorCodepoint(codepoints[cur])) {
        cur += 1;
    }
    if (cur < codepoints.len) {
        const cls = classifyFallback(codepoints[cur]);
        while (cur < codepoints.len and classifyFallback(codepoints[cur]) == cls) {
            cur += 1;
        }
    }
    const dist = cur - caret;
    return if (dist > 0) dist else null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn utf8ToCodepoints(alloc: std.mem.Allocator, s: []const u8) ![]u21 {
    var list: std.ArrayList(u21) = .empty;
    errdefer list.deinit(alloc);
    const view = try std.unicode.Utf8View.init(s);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        try list.append(alloc, cp);
    }
    return list.toOwnedSlice(alloc);
}

fn codepointsToUtf8(alloc: std.mem.Allocator, cps: []const u21) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    var buf: [4]u8 = undefined;
    for (cps) |cp| {
        const len = try std.unicode.utf8Encode(cp, &buf);
        try list.appendSlice(alloc, buf[0..len]);
    }
    return list.toOwnedSlice(alloc);
}

test "cjk_word: pure ASCII returns null for navigation and selection" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const ascii = try utf8ToCodepoints(alloc, "git commit -m 'fix Surface.zig'");
    defer alloc.free(ascii);

    try testing.expect(segmentWord(ascii, 4) == null);
    try testing.expect(backwardWordDistance(ascii, ascii.len) == null);
    try testing.expect(forwardWordDistance(ascii, 0) == null);
    try testing.expect(backwardWordDistance(ascii, 10) == null);
    try testing.expect(forwardWordDistance(ascii, 10) == null);
}

test "cjk_word: macOS Chinese backward and forward word jumps" {
    if (comptime builtin.target.os.tag != .macos) return;

    const testing = std.testing;
    const alloc = testing.allocator;

    // "我 | 感觉 | 我们 | 终端 | 对 | 中文 | 的 | 分词 | 做 | 得 | 不好 | 啊"
    const cps = try utf8ToCodepoints(alloc, "我感觉我们终端对中文的分词做得不好啊");
    defer alloc.free(cps);

    // Step backward from the end and verify every jump lands on a Chinese word.
    var backwards: std.ArrayList([]u8) = .empty;
    defer {
        for (backwards.items) |item| alloc.free(item);
        backwards.deinit(alloc);
    }

    var caret = cps.len;
    while (caret > 0) {
        const dist = backwardWordDistance(cps, caret) orelse break;
        const word = try codepointsToUtf8(alloc, cps[caret - dist .. caret]);
        try backwards.append(alloc, word);
        caret -= dist;
    }

    try testing.expectEqual(@as(usize, 0), caret);
    try testing.expectEqual(@as(usize, 12), backwards.items.len);
    try testing.expectEqualStrings("啊", backwards.items[0]);
    try testing.expectEqualStrings("不好", backwards.items[1]);
    try testing.expectEqualStrings("分词", backwards.items[4]);
    try testing.expectEqualStrings("中文", backwards.items[6]);
    try testing.expectEqualStrings("终端", backwards.items[8]);
    try testing.expectEqualStrings("我们", backwards.items[9]);
    try testing.expectEqualStrings("感觉", backwards.items[10]);
    try testing.expectEqualStrings("我", backwards.items[11]);

    // Step forward from 0 and verify symmetric segmentation.
    var forwards: std.ArrayList([]u8) = .empty;
    defer {
        for (forwards.items) |item| alloc.free(item);
        forwards.deinit(alloc);
    }

    caret = 0;
    while (caret < cps.len) {
        const dist = forwardWordDistance(cps, caret) orelse break;
        const word = try codepointsToUtf8(alloc, cps[caret .. caret + dist]);
        try forwards.append(alloc, word);
        caret += dist;
    }

    try testing.expectEqual(cps.len, caret);
    try testing.expectEqual(@as(usize, 12), forwards.items.len);
    try testing.expectEqualStrings("我", forwards.items[0]);
    try testing.expectEqualStrings("感觉", forwards.items[1]);
    try testing.expectEqualStrings("我们", forwards.items[2]);
    try testing.expectEqualStrings("终端", forwards.items[3]);
    try testing.expectEqualStrings("中文", forwards.items[5]);
    try testing.expectEqualStrings("分词", forwards.items[7]);
    try testing.expectEqualStrings("不好", forwards.items[10]);
    try testing.expectEqualStrings("啊", forwards.items[11]);
}

test "cjk_word: macOS Chinese punctuation and mixed ASCII boundaries" {
    if (comptime builtin.target.os.tag != .macos) return;

    const testing = std.testing;
    const alloc = testing.allocator;

    // Punctuation skipped on word jumps: "什么是上游，|什么是下游啊？" -> back over "上游，"
    const punct = try utf8ToCodepoints(alloc, "什么是上游，什么是下游啊？");
    defer alloc.free(punct);

    // Caret right after "，" (index 6): jumps back 3 chars ("上游，") to index 3.
    try testing.expectEqual(@as(?usize, 3), backwardWordDistance(punct, 6));
    // Caret right before "，" (index 5): jumps forward 3 chars ("，什么") to index 8.
    try testing.expectEqual(@as(?usize, 3), forwardWordDistance(punct, 5));

    // Mixed ASCII attached to CJK: "Code的Option|" must stop before "Option"
    // rather than letting the shell jump across "Code的Option".
    const mixed = try utf8ToCodepoints(alloc, "Claude Code的Option");
    defer alloc.free(mixed);
    try testing.expectEqual(@as(?usize, 6), backwardWordDistance(mixed, mixed.len));
    // Caret right after "Code" (index 11) has only ASCII to the left -> native fallback.
    try testing.expect(backwardWordDistance(mixed, 11) == null);
    // Caret right before "Code" (index 7) has "Code的Option" to the right -> stops after "Code".
    try testing.expectEqual(@as(?usize, 4), forwardWordDistance(mixed, 7));

    // Prompt prefix before CJK: "❯ |我感觉" has only "❯ " to the left -> native fallback.
    const prompt_line = try utf8ToCodepoints(alloc, "❯ 我感觉");
    defer alloc.free(prompt_line);
    try testing.expect(backwardWordDistance(prompt_line, 2) == null);
    try testing.expectEqual(@as(?usize, 1), backwardWordDistance(prompt_line, 3));
}

test "cjk_word: macOS middle-of-word and surrogate pair (emoji) handling" {
    if (comptime builtin.target.os.tag != .macos) return;

    const testing = std.testing;
    const alloc = testing.allocator;

    // Caret in the middle of "感觉" (index 2, between '感' and '觉'):
    const mid = try utf8ToCodepoints(alloc, "我感觉我们");
    defer alloc.free(mid);
    try testing.expectEqual(@as(?usize, 1), backwardWordDistance(mid, 2));
    try testing.expectEqual(@as(?usize, 1), forwardWordDistance(mid, 2));

    // Emoji (surrogate pair in UTF-16) followed by Chinese words:
    const emoji = try utf8ToCodepoints(alloc, "测试😀中文分词");
    defer alloc.free(emoji);
    // Click on '分' (index 5) or '词' (index 6) -> selects "分词" [5, 7)
    const r = segmentWord(emoji, 5).?;
    try testing.expectEqual(@as(usize, 5), r.start);
    try testing.expectEqual(@as(usize, 7), r.end);
    // Backward from end (7) jumps 2 ("分词")
    try testing.expectEqual(@as(?usize, 2), backwardWordDistance(emoji, 7));
}
