//! Frecency 排序（recency × frequency）+ 磁盘持久化。
//!
//! 线性衰减：
//!     decay = clamp(1 - days_since_last_use * 0.05, 0, 1)
//!     score = min(count * 10 * decay, 100)
//! 20 天后完全衰减到 0。
//!
//! 磁盘格式：`<appSupport>/agentic-launcher/ranking.tsv`（appSupport 即
//! `~/Library/Application Support/<bundle_id>/`，本项目 bundle_id = dev.adeck.mac）。
//! 每行 `<key>\t<count>\t<last_used_unix>`。用 TSV 而不是 TOML 是为了不引入
//! 第三方依赖；key 里禁止出现 tab 或换行（app 路径不会含这些字符）。

const std = @import("std");
const Allocator = std.mem.Allocator;
const Config = @import("Config.zig");
const global = @import("../global.zig");
const compat_file = @import("../lib/compat/file.zig");

/// 每个 key 的排名记录。
pub const Entry = struct {
    count: u32 = 0,
    last_used: i64 = 0, // Unix seconds
};

/// 计算 frecency 分数。
pub fn score(entry: Entry, now_seconds: i64) i32 {
    const delta = now_seconds - entry.last_used;
    const days = @as(f64, @floatFromInt(if (delta < 0) 0 else delta)) / 86400.0;
    var decay = 1.0 - days * 0.05;
    if (decay < 0.0) decay = 0.0;
    if (decay > 1.0) decay = 1.0;
    const raw_f = @as(f64, @floatFromInt(entry.count)) * 10.0 * decay;
    const raw: i32 = @intFromFloat(raw_f);
    return if (raw > 100) 100 else raw;
}

/// 内存中的排名表 + 持久化。线程不安全；调用者需持有 `Store` 的 mutex。
pub const Table = struct {
    alloc: Allocator,
    /// key -> Entry。key 由本表拥有（dupe 存入）。
    map: std.StringHashMap(Entry),
    /// 持久化文件名（相对 rootDir）。默认 app 排名用 `ranking.tsv`，命令历史
    /// 复用同一套结构但落到 `command-history.tsv`。
    filename: []const u8 = "ranking.tsv",

    pub fn init(alloc: Allocator) Table {
        return initNamed(alloc, "ranking.tsv");
    }

    /// 同 `init`，但落盘到 rootDir 下的自定义文件名。
    pub fn initNamed(alloc: Allocator, filename: []const u8) Table {
        return .{ .alloc = alloc, .map = std.StringHashMap(Entry).init(alloc), .filename = filename };
    }

    pub fn deinit(self: *Table) void {
        var it = self.map.iterator();
        while (it.next()) |kv| self.alloc.free(kv.key_ptr.*);
        self.map.deinit();
    }

    pub fn get(self: *const Table, key: []const u8) Entry {
        return self.map.get(key) orelse .{};
    }

    /// 增加一次使用，返回新的 frecency 分数。
    pub fn increment(self: *Table, key: []const u8, now: i64) !i32 {
        const gop = try self.map.getOrPut(key);
        if (!gop.found_existing) {
            gop.key_ptr.* = try self.alloc.dupe(u8, key);
            gop.value_ptr.* = .{ .count = 0, .last_used = 0 };
        }
        gop.value_ptr.count +|= 1;
        gop.value_ptr.last_used = now;
        return score(gop.value_ptr.*, now);
    }

    /// 磁盘路径。调用者需释放。
    pub fn diskPath(alloc: Allocator) ![]const u8 {
        return try Config.pathIn(alloc, "ranking.tsv");
    }

    /// 从磁盘加载。文件不存在返回空表；解析失败的行会被静默跳过。
    pub fn load(alloc: Allocator) !Table {
        return loadNamed(alloc, "ranking.tsv");
    }

    /// 同 `load`，但从 rootDir 下的自定义文件名加载。
    pub fn loadNamed(alloc: Allocator, filename: []const u8) !Table {
        var table = initNamed(alloc, filename);
        errdefer table.deinit();

        const path = try Config.pathIn(alloc, filename);
        defer alloc.free(path);

        const file = std.Io.Dir.openFileAbsolute(global.io(), path, .{}) catch |err| switch (err) {
            error.FileNotFound => return table,
            else => return err,
        };
        defer file.close(global.io());

        const contents = try compat_file.readToEndAlloc(file, alloc, 4 * 1024 * 1024);
        defer alloc.free(contents);

        var lines = std.mem.splitScalar(u8, contents, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \r");
            if (trimmed.len == 0) continue;
            var fields = std.mem.splitScalar(u8, trimmed, '\t');
            const key = fields.next() orelse continue;
            const count_s = fields.next() orelse continue;
            const last_used_s = fields.next() orelse continue;
            const count = std.fmt.parseInt(u32, count_s, 10) catch continue;
            const last_used = std.fmt.parseInt(i64, last_used_s, 10) catch continue;

            const owned = try alloc.dupe(u8, key);
            errdefer alloc.free(owned);
            const gop = try table.map.getOrPut(owned);
            if (gop.found_existing) {
                alloc.free(owned);
            } else {
                gop.key_ptr.* = owned;
            }
            gop.value_ptr.* = .{ .count = count, .last_used = last_used };
        }
        return table;
    }

    pub const SnapshotEntry = struct {
        key: []u8,
        count: u32,
        last_used: i64,
    };

    pub fn freeSnapshot(alloc: Allocator, entries: []SnapshotEntry) void {
        for (entries) |e| alloc.free(e.key);
        alloc.free(entries);
    }

    /// Capture an owned copy of all entries so disk I/O can run outside any mutex.
    pub fn snapshot(self: *const Table, alloc: Allocator) ![]SnapshotEntry {
        var out: std.ArrayList(SnapshotEntry) = .empty;
        errdefer {
            for (out.items) |e| alloc.free(e.key);
            out.deinit(alloc);
        }
        try out.ensureTotalCapacity(alloc, self.map.count());
        var it = self.map.iterator();
        while (it.next()) |kv| {
            if (std.mem.indexOfAny(u8, kv.key_ptr.*, "\t\n") != null) continue;
            const duped = try alloc.dupe(u8, kv.key_ptr.*);
            errdefer alloc.free(duped);
            out.appendAssumeCapacity(.{
                .key = duped,
                .count = kv.value_ptr.count,
                .last_used = kv.value_ptr.last_used,
            });
        }
        return try out.toOwnedSlice(alloc);
    }

    /// Atomically write a previously captured snapshot to `<rootDir>/<filename>`
    /// without touching the live table.
    pub fn saveSnapshot(
        alloc: Allocator,
        filename: []const u8,
        entries: []const SnapshotEntry,
    ) !void {
        const root = try Config.rootDir(alloc);
        defer alloc.free(root);
        std.Io.Dir.createDirAbsolute(global.io(), root, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };

        const path = try Config.pathIn(alloc, filename);
        defer alloc.free(path);

        const tmp_path = try std.fmt.allocPrint(alloc, "{s}.tmp", .{path});
        defer alloc.free(tmp_path);

        {
            const file = try std.Io.Dir.createFileAbsolute(global.io(), tmp_path, .{ .truncate = true });
            defer file.close(global.io());

            var buf: [4096]u8 = undefined;
            var w = file.writer(global.io(), &buf);
            const iface = &w.interface;

            for (entries) |e| {
                if (std.mem.indexOfAny(u8, e.key, "\t\n") != null) continue;
                try iface.print("{s}\t{d}\t{d}\n", .{
                    e.key,
                    e.count,
                    e.last_used,
                });
            }
            try iface.flush();
        }

        try std.Io.Dir.renameAbsolute(tmp_path, path, global.io());
    }

    /// Evict the oldest entries (lowest `last_used`, tie-breaking by lowest `count`)
    /// so the table stays bounded at `max_entries` and never exceeds load limits.
    pub fn pruneOldest(self: *Table, max_entries: usize) void {
        if (self.map.count() <= max_entries) return;

        const SortItem = struct {
            key: []const u8,
            last_used: i64,
            count: u32,

            fn newer(_: void, a: @This(), b: @This()) bool {
                if (a.last_used != b.last_used) return a.last_used > b.last_used;
                return a.count > b.count;
            }
        };

        var items: std.ArrayList(SortItem) = .empty;
        defer items.deinit(self.alloc);
        items.ensureTotalCapacity(self.alloc, self.map.count()) catch return;

        var it = self.map.iterator();
        while (it.next()) |kv| {
            items.appendAssumeCapacity(.{
                .key = kv.key_ptr.*,
                .last_used = kv.value_ptr.last_used,
                .count = kv.value_ptr.count,
            });
        }

        std.mem.sort(SortItem, items.items, {}, SortItem.newer);
        for (items.items[max_entries..]) |stale| {
            if (self.map.fetchRemove(stale.key)) |removed| {
                self.alloc.free(removed.key);
            }
        }
    }

    /// Atomically persist the full table to disk.
    pub fn save(self: *const Table) !void {
        const snap = try self.snapshot(self.alloc);
        defer freeSnapshot(self.alloc, snap);
        try saveSnapshot(self.alloc, self.filename, snap);
    }
};

test "frecency 全新记录得 0 分" {
    try std.testing.expectEqual(@as(i32, 0), score(.{}, 0));
}
test "frecency 上限 100" {
    const now: i64 = 1_700_000_000;
    const s = score(.{ .count = 999, .last_used = now }, now);
    try std.testing.expectEqual(@as(i32, 100), s);
}
test "frecency 20 天后衰减到 0" {
    const now: i64 = 1_700_000_000;
    const twenty_days_ago = now - 20 * 86400;
    const s = score(.{ .count = 5, .last_used = twenty_days_ago }, now);
    try std.testing.expectEqual(@as(i32, 0), s);
}
test "Table.increment 新增 + 更新" {
    const testing = std.testing;
    var t = Table.init(testing.allocator);
    defer t.deinit();

    const now: i64 = 1_700_000_000;
    _ = try t.increment("/Applications/Firefox.app", now);
    _ = try t.increment("/Applications/Firefox.app", now);
    const e = t.get("/Applications/Firefox.app");
    try testing.expectEqual(@as(u32, 2), e.count);
    try testing.expectEqual(now, e.last_used);
}

test "Table.pruneOldest retains newest entries and frees evicted keys" {
    const testing = std.testing;
    var t = Table.initNamed(testing.allocator, "test-prune.tsv");
    defer t.deinit();

    _ = try t.increment("cmd-old", 100);
    _ = try t.increment("cmd-mid", 200);
    _ = try t.increment("cmd-new", 300);
    _ = try t.increment("cmd-tie-low", 250);
    _ = try t.increment("cmd-tie-high", 250);
    _ = try t.increment("cmd-tie-high", 250);

    t.pruneOldest(3);
    try testing.expectEqual(@as(usize, 3), t.map.count());
    try testing.expectEqual(@as(u32, 1), t.get("cmd-new").count);
    try testing.expectEqual(@as(u32, 2), t.get("cmd-tie-high").count);
    try testing.expectEqual(@as(u32, 1), t.get("cmd-tie-low").count);
    try testing.expectEqual(@as(u32, 0), t.get("cmd-old").count);
    try testing.expectEqual(@as(u32, 0), t.get("cmd-mid").count);
}
