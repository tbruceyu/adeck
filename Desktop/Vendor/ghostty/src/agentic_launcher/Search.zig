//! 手写模糊匹配评分器。
//!
//! 分级（分越高越匹配）：
//!   exact          == query, 忽略大小写。100
//!   prefix         hay 以 query 开头。80
//!   word_boundary  hay 里有一个词以 query 开头（例如 "Visual Studio Code" 命中 "code"）。65
//!   contains       hay 包含 query 子串。40
//!   camel          camelCase 大写首字母匹配（"GC" -> "Google Chrome"）。55
//!   subsequence    query 的字符按序出现在 hay 里。25
//!
//! 没有匹配返回 `.none`。

const std = @import("std");

pub const Score = struct {
    total: i32 = 0,
    kind: Kind = .none,

    pub const Kind = enum { none, exact, prefix, word_boundary, camel, contains, subsequence };
};

/// 对 `haystack`（应用显示名，通常已小写化）与 `query` 计算匹配得分。
/// `query` 必须是**已归一化为小写**的字符串；`haystack` 用原始大小写传入。
pub fn scoreQuery(haystack: []const u8, query: []const u8) Score {
    if (query.len == 0 or haystack.len == 0) return .{};

    // 1. exact（大小写不敏感）
    if (std.ascii.eqlIgnoreCase(haystack, query)) {
        return .{ .total = 100, .kind = .exact };
    }

    // 2. prefix
    if (asciiStartsWithIgnoreCase(haystack, query)) {
        return .{ .total = 80, .kind = .prefix };
    }

    // 3. word_boundary（找到任一"词首"匹配）
    if (matchesWordBoundary(haystack, query)) {
        return .{ .total = 65, .kind = .word_boundary };
    }

    // 4. camel（把 hay 的大写首字母抽出来匹配 query）
    if (matchesCamel(haystack, query)) {
        return .{ .total = 55, .kind = .camel };
    }

    // 5. contains
    if (asciiIndexOfIgnoreCase(haystack, query) != null) {
        return .{ .total = 40, .kind = .contains };
    }

    // 6. subsequence
    if (matchesSubsequence(haystack, query)) {
        return .{ .total = 25, .kind = .subsequence };
    }

    return .{};
}

fn asciiStartsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}

fn asciiIndexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or needle.len > haystack.len) return null;
    var i: usize = 0;
    const stop = haystack.len - needle.len;
    while (i <= stop) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn matchesWordBoundary(haystack: []const u8, needle: []const u8) bool {
    // 词分隔符：空格 / '-' / '_' / '.'
    var i: usize = 0;
    while (i < haystack.len) : (i += 1) {
        const at_start = i == 0;
        const after_sep = !at_start and isWordSep(haystack[i - 1]);
        if (!(at_start or after_sep)) continue;
        if (i + needle.len > haystack.len) break;
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn isWordSep(c: u8) bool {
    return c == ' ' or c == '-' or c == '_' or c == '.';
}

fn matchesCamel(haystack: []const u8, needle: []const u8) bool {
    // 把 haystack 里的大写字母提取（第一个字母无论大小写都算）拼成串，然后大小写不敏感前缀匹配 needle。
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    for (haystack, 0..) |c, idx| {
        const is_upper = std.ascii.isUpper(c);
        if (idx == 0 or is_upper) {
            if (n >= buf.len) break;
            buf[n] = std.ascii.toLower(c);
            n += 1;
        }
    }
    return asciiStartsWithIgnoreCase(buf[0..n], needle);
}

fn matchesSubsequence(haystack: []const u8, needle: []const u8) bool {
    var hi: usize = 0;
    var ni: usize = 0;
    while (hi < haystack.len and ni < needle.len) : (hi += 1) {
        if (std.ascii.toLower(haystack[hi]) == std.ascii.toLower(needle[ni])) ni += 1;
    }
    return ni == needle.len;
}

test "空 query 返回 none" {
    try std.testing.expectEqual(Score.Kind.none, scoreQuery("Firefox", "").kind);
}
test "exact 匹配得分最高" {
    try std.testing.expectEqual(Score.Kind.exact, scoreQuery("firefox", "firefox").kind);
    try std.testing.expectEqual(Score.Kind.exact, scoreQuery("Firefox", "firefox").kind);
}
test "prefix > word_boundary > contains" {
    const pref = scoreQuery("Firefox", "fire");
    const wb = scoreQuery("Visual Studio Code", "code");
    const cont = scoreQuery("Waterfire", "fire");
    try std.testing.expect(pref.total > wb.total);
    try std.testing.expect(wb.total > cont.total);
}
test "camelCase 首字母" {
    try std.testing.expectEqual(Score.Kind.camel, scoreQuery("Google Chrome", "gc").kind);
    try std.testing.expectEqual(Score.Kind.camel, scoreQuery("VisualStudioCode", "vsc").kind);
}
test "subsequence 兜底" {
    try std.testing.expectEqual(Score.Kind.subsequence, scoreQuery("Firefox", "ffx").kind);
}
test "完全无关返回 none" {
    try std.testing.expectEqual(Score.Kind.none, scoreQuery("Firefox", "xyz").kind);
}
