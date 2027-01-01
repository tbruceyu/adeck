//! 片段扩展（Snippet expansion）+ 磁盘持久化。
//!
//! 片段有 id/name/keyword/expansion 四个字段；`expansion` 里可包含占位符：
//! `{date}` `{time}` `{clipboard}` `{uuid}`。
//!
//! 磁盘格式：`<appSupport>/agentic-launcher/snippets.json`，普通 JSON 数组
//! `[{"id":"..","name":"..","keyword":"..","expansion":".."}]`。因为 snippets
//! 数量小、字段简单，用 std.json 即可，避免引 TOML。

const std = @import("std");
const Allocator = std.mem.Allocator;
const Config = @import("Config.zig");
const global = @import("../global.zig");
const compat_file = @import("../lib/compat/file.zig");

pub const Snippet = struct {
    id: []const u8,
    name: []const u8,
    keyword: []const u8,
    expansion: []const u8,
};

/// 拥有内部字节的 Snippet 集合。
pub const List = struct {
    alloc: Allocator,
    items: []Snippet,

    pub fn deinit(self: *List) void {
        for (self.items) |s| {
            self.alloc.free(s.id);
            self.alloc.free(s.name);
            self.alloc.free(s.keyword);
            self.alloc.free(s.expansion);
        }
        self.alloc.free(self.items);
    }

    /// 从磁盘加载。文件不存在返回空 list。
    pub fn load(alloc: Allocator) !List {
        const path = try Config.pathIn(alloc, "snippets.json");
        defer alloc.free(path);

        const contents = readFileAllOrEmpty(alloc, path) catch |err| switch (err) {
            error.FileNotFound => return .{ .alloc = alloc, .items = &.{} },
            else => return err,
        };
        defer alloc.free(contents);
        if (contents.len == 0) return .{ .alloc = alloc, .items = &.{} };

        return try parseJson(alloc, contents);
    }

    /// 从 JSON 字符串解析（供 CAPI al_snippets_save 复用同一路径）。
    pub fn parseJson(alloc: Allocator, json_bytes: []const u8) !List {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{});
        defer parsed.deinit();

        var out: std.ArrayList(Snippet) = .empty;
        errdefer {
            for (out.items) |s| {
                alloc.free(s.id);
                alloc.free(s.name);
                alloc.free(s.keyword);
                alloc.free(s.expansion);
            }
            out.deinit(alloc);
        }
        switch (parsed.value) {
            .array => |arr| {
                for (arr.items) |v| {
                    if (v != .object) continue;
                    const obj = v.object;
                    const id = try dupeField(alloc, obj, "id");
                    errdefer alloc.free(id);
                    const name = try dupeField(alloc, obj, "name");
                    errdefer alloc.free(name);
                    const keyword = try dupeField(alloc, obj, "keyword");
                    errdefer alloc.free(keyword);
                    const expansion = try dupeField(alloc, obj, "expansion");
                    errdefer alloc.free(expansion);
                    try out.append(alloc, .{
                        .id = id,
                        .name = name,
                        .keyword = keyword,
                        .expansion = expansion,
                    });
                }
            },
            else => {},
        }
        return .{ .alloc = alloc, .items = try out.toOwnedSlice(alloc) };
    }

    /// 写入磁盘，原子写。
    pub fn save(self: *const List) !void {
        const alloc = self.alloc;
        const root = try Config.rootDir(alloc);
        defer alloc.free(root);
        std.Io.Dir.createDirAbsolute(global.io(), root, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const path = try Config.pathIn(alloc, "snippets.json");
        defer alloc.free(path);
        const tmp = try std.fmt.allocPrint(alloc, "{s}.tmp", .{path});
        defer alloc.free(tmp);
        {
            const f = try std.Io.Dir.createFileAbsolute(global.io(), tmp, .{ .truncate = true });
            defer f.close(global.io());
            var buf: [4096]u8 = undefined;
            var w = f.writer(global.io(), &buf);
            const iface = &w.interface;
            try iface.writeByte('[');
            for (self.items, 0..) |s, i| {
                if (i != 0) try iface.writeByte(',');
                try iface.writeByte('{');
                try writeJsonField(iface, "id", s.id, true);
                try iface.writeByte(',');
                try writeJsonField(iface, "name", s.name, true);
                try iface.writeByte(',');
                try writeJsonField(iface, "keyword", s.keyword, true);
                try iface.writeByte(',');
                try writeJsonField(iface, "expansion", s.expansion, false);
                try iface.writeByte('}');
            }
            try iface.writeByte(']');
            try iface.flush();
        }
        try std.Io.Dir.renameAbsolute(tmp, path, global.io());
    }
};

fn readFileAllOrEmpty(alloc: Allocator, path: []const u8) ![]u8 {
    const f = try std.Io.Dir.openFileAbsolute(global.io(), path, .{});
    defer f.close(global.io());
    return try compat_file.readToEndAlloc(f, alloc, 4 * 1024 * 1024);
}

fn dupeField(alloc: Allocator, obj: std.json.ObjectMap, key: []const u8) ![]u8 {
    const v = obj.get(key) orelse return try alloc.dupe(u8, "");
    return switch (v) {
        .string => |s| try alloc.dupe(u8, s),
        else => try alloc.dupe(u8, ""),
    };
}

fn writeJsonField(w: anytype, key: []const u8, value: []const u8, comptime _: bool) !void {
    try w.writeByte('"');
    try w.writeAll(key);
    try w.writeAll("\":\"");
    for (value) |ch| {
        switch (ch) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F => try w.print("\\u{x:0>4}", .{ch}),
            else => try w.writeByte(ch),
        }
    }
    try w.writeByte('"');
}

/// 使用给定的时间和剪贴板值替换占位符。返回新分配的字符串。
///
/// 支持的占位符：
///   {date}      -> YYYY-MM-DD (UTC)
///   {time}      -> HH:MM:SS (UTC)
///   {clipboard} -> clipboard_or_empty
///   {uuid}      -> 随机 UUID v4
pub fn expand(
    alloc: Allocator,
    expansion: []const u8,
    clipboard: []const u8,
    now_seconds: i64,
    uuid_bytes: [16]u8,
) ![]u8 {
    var buf = try std.ArrayList(u8).initCapacity(alloc, expansion.len);
    errdefer buf.deinit(alloc);

    var i: usize = 0;
    while (i < expansion.len) {
        if (expansion[i] == '{') {
            if (matchPlaceholder(expansion[i..], "{date}")) |len| {
                try writeDate(&buf, alloc, now_seconds);
                i += len;
                continue;
            }
            if (matchPlaceholder(expansion[i..], "{time}")) |len| {
                try writeTime(&buf, alloc, now_seconds);
                i += len;
                continue;
            }
            if (matchPlaceholder(expansion[i..], "{clipboard}")) |len| {
                try buf.appendSlice(alloc, clipboard);
                i += len;
                continue;
            }
            if (matchPlaceholder(expansion[i..], "{uuid}")) |len| {
                try writeUuid(&buf, alloc, uuid_bytes);
                i += len;
                continue;
            }
        }
        try buf.append(alloc, expansion[i]);
        i += 1;
    }
    return try buf.toOwnedSlice(alloc);
}

fn matchPlaceholder(text: []const u8, marker: []const u8) ?usize {
    if (text.len < marker.len) return null;
    if (std.mem.eql(u8, text[0..marker.len], marker)) return marker.len;
    return null;
}

fn writeDate(buf: *std.ArrayList(u8), alloc: Allocator, now_seconds: i64) !void {
    const d = unixToDate(now_seconds);
    var tmp: [11]u8 = undefined;
    const s = try std.fmt.bufPrint(&tmp, "{d:0>4}-{d:0>2}-{d:0>2}", .{ d.year, d.month, d.day });
    try buf.appendSlice(alloc, s);
}

fn writeTime(buf: *std.ArrayList(u8), alloc: Allocator, now_seconds: i64) !void {
    const t = unixToTime(now_seconds);
    var tmp: [9]u8 = undefined;
    const s = try std.fmt.bufPrint(&tmp, "{d:0>2}:{d:0>2}:{d:0>2}", .{ t.hour, t.minute, t.second });
    try buf.appendSlice(alloc, s);
}

fn writeUuid(buf: *std.ArrayList(u8), alloc: Allocator, raw: [16]u8) !void {
    // RFC 4122 v4: xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx
    var b = raw;
    b[6] = (b[6] & 0x0F) | 0x40;
    b[8] = (b[8] & 0x3F) | 0x80;
    const hex = "0123456789abcdef";
    var out: [36]u8 = undefined;
    var j: usize = 0;
    for (b, 0..) |byte, idx| {
        if (idx == 4 or idx == 6 or idx == 8 or idx == 10) {
            out[j] = '-';
            j += 1;
        }
        out[j] = hex[byte >> 4];
        out[j + 1] = hex[byte & 0x0F];
        j += 2;
    }
    try buf.appendSlice(alloc, &out);
}

pub const Date = struct { year: u32, month: u32, day: u32 };
pub const Time = struct { hour: u32, minute: u32, second: u32 };

pub fn unixToDate(seconds: i64) Date {
    const days = @divFloor(seconds, 86400);
    return civilFromDays(days);
}

pub fn unixToTime(seconds: i64) Time {
    const sod = @mod(seconds, 86400);
    const sod_u: u64 = @intCast(if (sod < 0) sod + 86400 else sod);
    return .{
        .hour = @intCast(sod_u / 3600),
        .minute = @intCast((sod_u % 3600) / 60),
        .second = @intCast(sod_u % 60),
    };
}

/// Howard Hinnant 的 civil_from_days 算法（公有域）。
fn civilFromDays(days_since_epoch: i64) Date {
    const z = days_since_epoch + 719468;
    const era = @divFloor(if (z >= 0) z else z - 146096, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y_i: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u64 = doy - (153 * mp + 2) / 5 + 1;
    const m: u64 = if (mp < 10) mp + 3 else mp - 9;
    const y: i64 = if (m <= 2) y_i + 1 else y_i;
    return .{ .year = @intCast(y), .month = @intCast(m), .day = @intCast(d) };
}

test "占位符 date/time 替换" {
    const testing = std.testing;
    // 2024-01-15 12:34:56 UTC = 1705321996
    const out = try expand(testing.allocator, "on {date} at {time}", "", 1705321996, @as([16]u8, @splat(0)));
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("on 2024-01-15 at 12:33:16", out);
}

test "占位符 clipboard 替换" {
    const testing = std.testing;
    const out = try expand(testing.allocator, "you copied {clipboard}!", "hello", 0, @as([16]u8, @splat(0)));
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("you copied hello!", out);
}
