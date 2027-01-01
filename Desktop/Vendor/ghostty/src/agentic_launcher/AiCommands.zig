//! AI 命令定义。
//!
//! 单个命令是 `{ name, icon, prompt }` 三元组。默认值在首次加载时写入磁盘。
//! 磁盘格式：`<appSupport>/agentic-launcher/ai-commands.json`，JSON 数组。

const std = @import("std");
const Allocator = std.mem.Allocator;
const Config = @import("Config.zig");
const global = @import("../global.zig");
const compat_file = @import("../lib/compat/file.zig");

pub const AiCommand = struct {
    name: []const u8,
    icon: []const u8,
    prompt: []const u8,
};

pub const defaults = [_]AiCommand{
    .{ .name = "Fix Spelling", .icon = "textformat.abc", .prompt = "Fix any spelling or grammar mistakes in the following text. Return only the corrected text without any commentary." },
    .{ .name = "Improve Writing", .icon = "text.bubble", .prompt = "Improve the writing style of the following text while preserving its meaning. Return only the rewritten text." },
    .{ .name = "Summarize", .icon = "list.bullet.rectangle", .prompt = "Summarize the following text in three concise bullet points." },
    .{ .name = "Translate to English", .icon = "globe", .prompt = "Translate the following text to English. Return only the translation." },
};

pub const List = struct {
    alloc: Allocator,
    items: []AiCommand,

    pub fn deinit(self: *List) void {
        for (self.items) |c| {
            self.alloc.free(c.name);
            self.alloc.free(c.icon);
            self.alloc.free(c.prompt);
        }
        self.alloc.free(self.items);
    }

    /// 加载磁盘 JSON。若文件不存在，写入并返回默认命令。
    pub fn load(alloc: Allocator) !List {
        const path = try Config.pathIn(alloc, "ai-commands.json");
        defer alloc.free(path);

        const contents = readFileAllOrEmpty(alloc, path) catch |err| switch (err) {
            error.FileNotFound => return try seedDefaults(alloc),
            else => return err,
        };
        defer alloc.free(contents);
        if (contents.len == 0) return try seedDefaults(alloc);
        return try parseJson(alloc, contents);
    }

    pub fn parseJson(alloc: Allocator, json_bytes: []const u8) !List {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{});
        defer parsed.deinit();

        var out: std.ArrayList(AiCommand) = .empty;
        errdefer {
            for (out.items) |c| {
                alloc.free(c.name);
                alloc.free(c.icon);
                alloc.free(c.prompt);
            }
            out.deinit(alloc);
        }
        if (parsed.value == .array) {
            for (parsed.value.array.items) |v| {
                if (v != .object) continue;
                const obj = v.object;
                const name = try dupeField(alloc, obj, "name");
                errdefer alloc.free(name);
                const icon = try dupeField(alloc, obj, "icon");
                errdefer alloc.free(icon);
                const prompt = try dupeField(alloc, obj, "prompt");
                errdefer alloc.free(prompt);
                try out.append(alloc, .{ .name = name, .icon = icon, .prompt = prompt });
            }
        }
        return .{ .alloc = alloc, .items = try out.toOwnedSlice(alloc) };
    }

    pub fn save(self: *const List) !void {
        const alloc = self.alloc;
        const root = try Config.rootDir(alloc);
        defer alloc.free(root);
        std.Io.Dir.createDirAbsolute(global.io(), root, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const path = try Config.pathIn(alloc, "ai-commands.json");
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
            for (self.items, 0..) |cmd, i| {
                if (i != 0) try iface.writeByte(',');
                try iface.writeByte('{');
                try writeJsonField(iface, "name", cmd.name);
                try iface.writeByte(',');
                try writeJsonField(iface, "icon", cmd.icon);
                try iface.writeByte(',');
                try writeJsonField(iface, "prompt", cmd.prompt);
                try iface.writeByte('}');
            }
            try iface.writeByte(']');
            try iface.flush();
        }
        try std.Io.Dir.renameAbsolute(tmp, path, global.io());
    }
};

fn seedDefaults(alloc: Allocator) !List {
    var items = try alloc.alloc(AiCommand, defaults.len);
    errdefer alloc.free(items);
    var owned: usize = 0;
    errdefer for (items[0..owned]) |c| {
        alloc.free(c.name);
        alloc.free(c.icon);
        alloc.free(c.prompt);
    };
    for (defaults, 0..) |src, i| {
        items[i] = .{
            .name = try alloc.dupe(u8, src.name),
            .icon = try alloc.dupe(u8, src.icon),
            .prompt = try alloc.dupe(u8, src.prompt),
        };
        owned = i + 1;
    }
    var l: List = .{ .alloc = alloc, .items = items };
    l.save() catch {}; // 首次写入失败不影响返回。
    return l;
}

fn readFileAllOrEmpty(alloc: Allocator, path: []const u8) ![]u8 {
    const f = try std.Io.Dir.openFileAbsolute(global.io(), path, .{});
    defer f.close(global.io());
    return try compat_file.readToEndAlloc(f, alloc, 1 * 1024 * 1024);
}

fn dupeField(alloc: Allocator, obj: std.json.ObjectMap, key: []const u8) ![]u8 {
    const v = obj.get(key) orelse return try alloc.dupe(u8, "");
    return switch (v) {
        .string => |s| try alloc.dupe(u8, s),
        else => try alloc.dupe(u8, ""),
    };
}

fn writeJsonField(w: anytype, key: []const u8, value: []const u8) !void {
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
