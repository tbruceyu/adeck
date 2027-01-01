//! AgenticLauncher C ABI 表面。
//!
//! 这里集中导出 30 个 `al_*` 符号，供 macOS Swift 前端调用（`include/ghostty.h`
//! 里有对应声明）。**所有** 返回 `const char*` 的函数都由本模块用 `Store.allocator()`
//! 分配 NUL 结尾字节；调用方必须通过 `al_free_string` 归还。
//!
//! 阶段 1：全部返回占位空 JSON / 0，仅用于让 libghostty 能链接、Swift 侧可以先
//! 拿到符号写 UI。真正的实现按里程碑分批填。

const std = @import("std");
const builtin = @import("builtin");
const al = @import("main.zig");
const Store = al.Store;
const Discovery = al.Discovery;
const Search = al.Search;
const Ranking = al.Ranking;
const Commands = al.Commands;
const Clipboard = al.Clipboard;
const Snippets = al.Snippets;
const AiCommands = al.AiCommands;

/// 用全局 allocator 拷贝一份 NUL 结尾字符串，返回给 C。
fn dupeZOrNull(s: []const u8) ?[*:0]u8 {
    const alloc = Store.allocator();
    const copy = alloc.dupeSentinel(u8, s, 0) catch return null;
    return copy.ptr;
}

/// 内部工具：把字面量当作 owned 字符串返回。用于阶段 1 的占位。
fn returnStatic(comptime s: []const u8) [*:0]u8 {
    const empty = dupeZOrNull(s) orelse @panic("agentic-launcher: OOM in return");
    return empty;
}

// =====================================================================
// memory / config
// =====================================================================

/// 释放由 `al_*` 返回的字符串（NUL 结尾）。
pub export fn al_free_string(s: ?[*:0]u8) callconv(.c) void {
    const ptr = s orelse return;
    const len = std.mem.len(ptr);
    Store.allocator().free(ptr[0 .. len + 1]);
}

pub export fn al_config_load() callconv(.c) ?[*:0]u8 {
    return returnStatic("{}");
}

pub export fn al_config_save(json: ?[*:0]const u8) callconv(.c) i32 {
    _ = json;
    return 0;
}

// =====================================================================
// apps / search / ranking
// =====================================================================

/// JSON 化一个 AppEntry 数组：`[{display_name, search_name, path, has_icon,
/// ranking, is_favourite}, ...]`。返回 dupeZ 的字符串（调用者负责释放）。
fn entriesToJson(alloc: std.mem.Allocator, entries: []const Discovery.AppEntry) !?[*:0]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);

    try buf.append(alloc, '[');
    for (entries, 0..) |e, i| {
        if (i != 0) try buf.append(alloc, ',');
        try buf.append(alloc, '{');
        try writeJsonField(alloc, &buf, "display_name", e.display_name, false);
        try buf.append(alloc, ',');
        try writeJsonField(alloc, &buf, "search_name", e.search_name, false);
        try buf.append(alloc, ',');
        try writeJsonField(alloc, &buf, "path", e.path, false);
        try buf.appendSlice(alloc, ",\"has_icon\":");
        try buf.appendSlice(alloc, if (e.has_icon) "true" else "false");
        try buf.appendSlice(alloc, ",\"is_favourite\":");
        try buf.appendSlice(alloc, if (e.is_favourite) "true" else "false");
        try buf.appendSlice(alloc, ",\"ranking\":");
        try appendFmt(alloc, &buf, "{d}", .{e.ranking});
        try buf.append(alloc, '}');
    }
    try buf.append(alloc, ']');
    return dupeZOrNull(buf.items);
}

fn writeJsonField(
    alloc: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    key: []const u8,
    value: []const u8,
    _: bool,
) !void {
    try buf.append(alloc, '"');
    try buf.appendSlice(alloc, key);
    try buf.appendSlice(alloc, "\":");
    try writeJsonString(alloc, buf, value);
}

fn appendFmt(
    alloc: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    comptime fmt: []const u8,
    args: anytype,
) !void {
    const formatted = try std.fmt.allocPrint(alloc, fmt, args);
    defer alloc.free(formatted);
    try buf.appendSlice(alloc, formatted);
}

fn writeJsonString(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8) !void {
    try buf.append(alloc, '"');
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(alloc, "\\\""),
            '\\' => try buf.appendSlice(alloc, "\\\\"),
            '\n' => try buf.appendSlice(alloc, "\\n"),
            '\r' => try buf.appendSlice(alloc, "\\r"),
            '\t' => try buf.appendSlice(alloc, "\\t"),
            0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F => try appendFmt(alloc, buf, "\\u{x:0>4}", .{c}),
            else => try buf.append(alloc, c),
        }
    }
    try buf.append(alloc, '"');
}

pub export fn al_discover_apps(store_icons: bool) callconv(.c) ?[*:0]u8 {
    _ = store_icons; // 目前暂不做图标提取；预留字段。
    _ = Store.rebuildAppIndex() catch return returnStatic("[]");

    Store.lock();
    defer Store.unlock();
    const idx = Store.appIndexLocked() orelse return returnStatic("[]");
    return entriesToJson(Store.allocator(), idx.entries) catch null;
}

/// 一个候选 hit：AppEntry + 匹配得分（用于排序）。
const ScoredEntry = struct {
    entry: *const Discovery.AppEntry,
    score: i32,
};

fn compareScoredDesc(_: void, a: ScoredEntry, b: ScoredEntry) bool {
    return a.score > b.score;
}

pub export fn al_search_apps(query: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    const q_ptr = query orelse return returnStatic("[]");
    const q_raw = std.mem.span(q_ptr);
    const alloc = Store.allocator();

    // 归一化 query：小写。
    const q_lower = alloc.dupe(u8, q_raw) catch return null;
    defer alloc.free(q_lower);
    for (q_lower) |*c| c.* = std.ascii.toLower(c.*);
    const q = std.mem.trim(u8, q_lower, " \t\n");
    if (q.len == 0) return returnStatic("[]");

    Store.lock();
    defer Store.unlock();
    const idx = Store.appIndexLocked() orelse return returnStatic("[]");

    var hits: std.ArrayList(ScoredEntry) = .empty;
    defer hits.deinit(alloc);

    for (idx.entries) |*e| {
        const s = Search.scoreQuery(e.display_name, q);
        if (s.kind == .none) continue;
        // ranking 最多加 50 分（对齐 Rust 版）。
        const rank_boost = @min(e.ranking, 50);
        hits.append(alloc, .{ .entry = e, .score = s.total + rank_boost }) catch return null;
    }

    std.mem.sort(ScoredEntry, hits.items, {}, compareScoredDesc);
    // 只保留前 50 条以控制返回大小。
    const limit = @min(hits.items.len, 50);

    // 构造只含 hits 的 entry slice 引用。
    var top: std.ArrayList(Discovery.AppEntry) = .empty;
    defer top.deinit(alloc);
    for (hits.items[0..limit]) |h| top.append(alloc, h.entry.*) catch return null;
    return entriesToJson(alloc, top.items) catch null;
}

pub export fn al_get_top_apps(limit: u64) callconv(.c) ?[*:0]u8 {
    const alloc = Store.allocator();
    Store.lock();
    defer Store.unlock();
    const idx = Store.appIndexLocked() orelse return returnStatic("[]");

    var hits: std.ArrayList(ScoredEntry) = .empty;
    defer hits.deinit(alloc);
    for (idx.entries) |*e| {
        if (e.ranking <= 0) continue;
        hits.append(alloc, .{ .entry = e, .score = e.ranking }) catch return null;
    }
    std.mem.sort(ScoredEntry, hits.items, {}, compareScoredDesc);
    const n = @min(hits.items.len, @as(usize, @intCast(limit)));

    var top: std.ArrayList(Discovery.AppEntry) = .empty;
    defer top.deinit(alloc);
    for (hits.items[0..n]) |h| top.append(alloc, h.entry.*) catch return null;
    return entriesToJson(alloc, top.items) catch null;
}

pub export fn al_increment_ranking(key: ?[*:0]const u8) callconv(.c) i32 {
    const key_ptr = key orelse return 0;
    const key_str = std.mem.span(key_ptr);
    return Store.bumpRanking(key_str) catch 0;
}

pub export fn al_get_ranking(key: ?[*:0]const u8) callconv(.c) i32 {
    const key_ptr = key orelse return 0;
    return Store.rankingScore(std.mem.span(key_ptr));
}

pub export fn al_update_ranking(app_path: ?[*:0]const u8) callconv(.c) void {
    const key_ptr = app_path orelse return;
    _ = Store.bumpRanking(std.mem.span(key_ptr)) catch {};
}

// =====================================================================
// command completion (shared by launcher + terminal autosuggestion)
// =====================================================================

fn suggestionsToJson(alloc: std.mem.Allocator, list: []const Commands.Suggestion) !?[*:0]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.append(alloc, '[');
    for (list, 0..) |s, i| {
        if (i != 0) try buf.append(alloc, ',');
        try buf.append(alloc, '{');
        try writeJsonField(alloc, &buf, "command", s.command, false);
        try buf.appendSlice(alloc, ",\"source\":");
        try writeJsonString(alloc, &buf, @tagName(s.source));
        try buf.append(alloc, '}');
    }
    try buf.append(alloc, ']');
    return dupeZOrNull(buf.items);
}

/// 返回 JSON 数组 `[{command, source}]`，最多 `limit` 条。
pub export fn al_commands_suggest(prefix: ?[*:0]const u8, limit: u64) callconv(.c) ?[*:0]u8 {
    const p = prefix orelse return returnStatic("[]");
    const alloc = Store.allocator();
    const list = Store.commandsSuggest(alloc, std.mem.span(p), @intCast(limit)) catch
        return returnStatic("[]");
    defer Commands.freeSuggestions(alloc, list);
    return suggestionsToJson(alloc, list) catch null;
}

/// Return command history records as JSON, excluding PATH candidates.
pub export fn al_commands_history(query: ?[*:0]const u8, limit: u64) callconv(.c) ?[*:0]u8 {
    const q = query orelse return returnStatic("[]");
    const alloc = Store.allocator();
    const list = Store.commandsHistory(alloc, std.mem.span(q), @intCast(limit)) catch
        return returnStatic("[]");
    defer Commands.freeSuggestions(alloc, list);
    return suggestionsToJson(alloc, list) catch null;
}

/// Record command execution and persist its recency.
pub export fn al_command_record(cmd: ?[*:0]const u8) callconv(.c) i32 {
    const c = cmd orelse return -1;
    Store.commandsRecord(std.mem.span(c));
    return 0;
}

/// Synchronously warm the command engine (PATH scan + shell history parse).
/// Blocks while building; invoke from a background thread.
pub export fn al_commands_warm() callconv(.c) void {
    Store.commandsWarm();
}

/// Flush any buffered command-history writes to disk.
pub export fn al_commands_flush() callconv(.c) void {
    Store.commandsFlush();
}

// =====================================================================
// clipboard
// =====================================================================

fn itemsToJson(alloc: std.mem.Allocator, items: []const Clipboard.Item) !?[*:0]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);

    try buf.append(alloc, '[');
    for (items, 0..) |it, i| {
        if (i != 0) try buf.append(alloc, ',');
        try buf.append(alloc, '{');
        try appendFmt(alloc, &buf, "\"id\":{d}", .{it.id});
        try buf.appendSlice(alloc, ",\"content_type\":");
        try writeJsonString(alloc, &buf, it.content_type.asStr());
        try buf.appendSlice(alloc, ",\"text\":");
        if (it.text) |t| try writeJsonString(alloc, &buf, t) else try buf.appendSlice(alloc, "null");
        try buf.appendSlice(alloc, ",\"file_path\":");
        if (it.file_path) |p| try writeJsonString(alloc, &buf, p) else try buf.appendSlice(alloc, "null");
        try buf.appendSlice(alloc, ",\"image_filename\":");
        if (it.image_filename) |n| try writeJsonString(alloc, &buf, n) else try buf.appendSlice(alloc, "null");
        try buf.appendSlice(alloc, ",\"source_app\":");
        if (it.source_app) |s| try writeJsonString(alloc, &buf, s) else try buf.appendSlice(alloc, "null");
        try appendFmt(alloc, &buf, ",\"hash\":{d}", .{it.hash});
        try appendFmt(alloc, &buf, ",\"last_copied_at\":{d}", .{it.last_copied_at});
        try appendFmt(alloc, &buf, ",\"copy_count\":{d}", .{it.copy_count});
        try buf.append(alloc, '}');
    }
    try buf.append(alloc, ']');
    return dupeZOrNull(buf.items);
}

fn freeItems(alloc: std.mem.Allocator, items: []Clipboard.Item) void {
    for (items) |*it| {
        var m = it.*;
        m.deinit(alloc);
    }
    alloc.free(items);
}

pub export fn al_clipboard_init(max_text: u64, max_image: u64) callconv(.c) i32 {
    Store.clipboardInit(.{ .max_text = max_text, .max_image = max_image }) catch return -1;
    return 0;
}

pub export fn al_clipboard_set_limits(max_text: u64, max_image: u64) callconv(.c) i32 {
    Store.clipboardSetLimits(.{ .max_text = max_text, .max_image = max_image }) catch return -1;
    return 0;
}

pub export fn al_clipboard_insert_text(text: ?[*:0]const u8, source_app: ?[*:0]const u8) callconv(.c) i64 {
    const tptr = text orelse return -1;
    Store.lock();
    defer Store.unlock();
    const cb = Store.clipboardLocked() orelse return -1;
    const src = if (source_app) |p| std.mem.span(p) else null;
    return cb.insertText(std.mem.span(tptr), src) catch -1;
}

pub export fn al_clipboard_insert_image(
    png: ?[*]const u8,
    len: u64,
    w: u32,
    h: u32,
    source_app: ?[*:0]const u8,
) callconv(.c) i64 {
    _ = w;
    _ = h;
    const pptr = png orelse return -1;
    Store.lock();
    defer Store.unlock();
    const cb = Store.clipboardLocked() orelse return -1;
    const src = if (source_app) |p| std.mem.span(p) else null;
    return cb.insertImage(pptr[0..@intCast(len)], src) catch -1;
}

pub export fn al_clipboard_insert_file(path: ?[*:0]const u8, source_app: ?[*:0]const u8) callconv(.c) i64 {
    const pptr = path orelse return -1;
    Store.lock();
    defer Store.unlock();
    const cb = Store.clipboardLocked() orelse return -1;
    const src = if (source_app) |p| std.mem.span(p) else null;
    return cb.insertFile(std.mem.span(pptr), src) catch -1;
}

pub export fn al_clipboard_image_dir() callconv(.c) ?[*:0]u8 {
    Store.lock();
    defer Store.unlock();
    const cb = Store.clipboardLocked() orelse return returnStatic("");
    return dupeZOrNull(cb.imageDir());
}

pub export fn al_clipboard_get_recent(limit: u64) callconv(.c) ?[*:0]u8 {
    return al_clipboard_get_recent_paged(limit, 0);
}

pub export fn al_clipboard_get_recent_paged(limit: u64, offset: u64) callconv(.c) ?[*:0]u8 {
    const alloc = Store.allocator();
    Store.lock();
    defer Store.unlock();
    const cb = Store.clipboardLocked() orelse return returnStatic("[]");
    const items = cb.recent(limit, offset) catch return returnStatic("[]");
    defer freeItems(alloc, items);
    return itemsToJson(alloc, items) catch null;
}

pub export fn al_clipboard_search(query: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    return al_clipboard_search_paged(query, 50, 0);
}

pub export fn al_clipboard_search_paged(query: ?[*:0]const u8, limit: u64, offset: u64) callconv(.c) ?[*:0]u8 {
    const alloc = Store.allocator();
    const qptr = query orelse return returnStatic("[]");
    const q = std.mem.span(qptr);
    Store.lock();
    defer Store.unlock();
    const cb = Store.clipboardLocked() orelse return returnStatic("[]");
    const items = cb.search(q, limit, offset) catch return returnStatic("[]");
    defer freeItems(alloc, items);
    return itemsToJson(alloc, items) catch null;
}

pub export fn al_clipboard_delete(id: i64) callconv(.c) i32 {
    Store.lock();
    defer Store.unlock();
    const cb = Store.clipboardLocked() orelse return -1;
    cb.delete(id) catch return -1;
    return 0;
}

pub export fn al_clipboard_clear() callconv(.c) i32 {
    Store.lock();
    defer Store.unlock();
    const cb = Store.clipboardLocked() orelse return -1;
    cb.clear() catch return -1;
    return 0;
}

// =====================================================================
// snippets
// =====================================================================

fn snippetsToJson(alloc: std.mem.Allocator, items: []const Snippets.Snippet) !?[*:0]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.append(alloc, '[');
    for (items, 0..) |s, i| {
        if (i != 0) try buf.append(alloc, ',');
        try buf.append(alloc, '{');
        try writeJsonField(alloc, &buf, "id", s.id, false);
        try buf.append(alloc, ',');
        try writeJsonField(alloc, &buf, "name", s.name, false);
        try buf.append(alloc, ',');
        try writeJsonField(alloc, &buf, "keyword", s.keyword, false);
        try buf.append(alloc, ',');
        try writeJsonField(alloc, &buf, "expansion", s.expansion, false);
        try buf.append(alloc, '}');
    }
    try buf.append(alloc, ']');
    return dupeZOrNull(buf.items);
}

pub export fn al_snippets_load() callconv(.c) ?[*:0]u8 {
    const alloc = Store.allocator();
    var list = Snippets.List.load(alloc) catch return returnStatic("[]");
    defer list.deinit();
    return snippetsToJson(alloc, list.items) catch null;
}

pub export fn al_snippets_save(json: ?[*:0]const u8) callconv(.c) i32 {
    const alloc = Store.allocator();
    const p = json orelse return -1;
    const bytes = std.mem.span(p);
    var list = Snippets.List.parseJson(alloc, bytes) catch return -1;
    defer list.deinit();
    list.save() catch return -1;
    return 0;
}

pub export fn al_snippet_expand(
    expansion: ?[*:0]const u8,
    clipboard: ?[*:0]const u8,
) callconv(.c) ?[*:0]u8 {
    const alloc = Store.allocator();
    const ex_ptr = expansion orelse return returnStatic("");
    const ex = std.mem.span(ex_ptr);
    const clip = if (clipboard) |p| std.mem.span(p) else "";
    const now = std.Io.Timestamp.now(Store.io(), .real).toSeconds();
    var uuid_bytes: [16]u8 = undefined;
    Store.io().random(&uuid_bytes);
    const out = Snippets.expand(alloc, ex, clip, now, uuid_bytes) catch return null;
    defer alloc.free(out);
    return dupeZOrNull(out);
}

// =====================================================================
// AI commands
// =====================================================================

fn aiCommandsToJson(alloc: std.mem.Allocator, items: []const AiCommands.AiCommand) !?[*:0]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.append(alloc, '[');
    for (items, 0..) |c2, i| {
        if (i != 0) try buf.append(alloc, ',');
        try buf.append(alloc, '{');
        try writeJsonField(alloc, &buf, "name", c2.name, false);
        try buf.append(alloc, ',');
        try writeJsonField(alloc, &buf, "icon", c2.icon, false);
        try buf.append(alloc, ',');
        try writeJsonField(alloc, &buf, "prompt", c2.prompt, false);
        try buf.append(alloc, '}');
    }
    try buf.append(alloc, ']');
    return dupeZOrNull(buf.items);
}

pub export fn al_ai_commands_load() callconv(.c) ?[*:0]u8 {
    const alloc = Store.allocator();
    var list = AiCommands.List.load(alloc) catch return returnStatic("[]");
    defer list.deinit();
    return aiCommandsToJson(alloc, list.items) catch null;
}

pub export fn al_ai_commands_save(json: ?[*:0]const u8) callconv(.c) i32 {
    const alloc = Store.allocator();
    const p = json orelse return -1;
    const bytes = std.mem.span(p);
    var list = AiCommands.List.parseJson(alloc, bytes) catch return -1;
    defer list.deinit();
    list.save() catch return -1;
    return 0;
}

// 内部测试：字符串 dupe / free 走了一遍全局 allocator。
test "al_free_string 释放 dupeZOrNull 返回的字符串" {
    const ptr = dupeZOrNull("hello") orelse return error.OutOfMemory;
    al_free_string(ptr);
}
