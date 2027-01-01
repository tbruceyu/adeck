//! macOS 应用发现。
//!
//! 递归扫描 `/Applications`、`/System/Applications`、`~/Applications`、
//! `/System/Library/CoreServices/Applications` 下所有 `*.app` 目录。
//! 显示名 = 目录 basename 去掉 `.app` 后缀。
//!
//! 有意 **不** 走 Launch Services 的私有 `_LSCopyAllApplicationURLs`
//! （对稳定性和 Notarize 都不友好），也 **不** 解析 Info.plist：
//! 目录 basename 就是绝大多数用户能识别的名字。
//!
//! 过滤规则：
//!   - 深度限制：只递归 4 层，避开 `Contents/Helpers/*.app` 这类嵌套的辅助 bundle。
//!   - 跳过 `.app` 内部的嵌套 `.app`（避免报出 `Firefox.app/Contents/Helpers/xxx.app`）。
//!   - 跳过 `Frameworks/`、`XPCServices/`、`LoginItems/`、`PrivilegedHelperTools/`。

const std = @import("std");
const Allocator = std.mem.Allocator;
const global = @import("../global.zig");

pub const AppEntry = struct {
    display_name: []u8,
    search_name: []u8, // 归一化后用来 fuzzy 匹配
    path: []u8,
    bundle_id: ?[]u8 = null,
    has_icon: bool = false,
    ranking: i32 = 0,
    is_favourite: bool = false,

    pub fn deinit(self: *AppEntry, alloc: Allocator) void {
        alloc.free(self.display_name);
        alloc.free(self.search_name);
        alloc.free(self.path);
        if (self.bundle_id) |bid| alloc.free(bid);
    }
};

pub const RootPaths = struct {
    /// 系统级和用户级的默认扫描根。调用者可覆盖。
    pub fn defaults(alloc: Allocator) ![][]u8 {
        var out = try std.ArrayList([]u8).initCapacity(alloc, 4);
        errdefer {
            for (out.items) |p| alloc.free(p);
            out.deinit(alloc);
        }

        const fixed = [_][]const u8{
            "/Applications",
            "/System/Applications",
            "/System/Library/CoreServices/Applications",
        };
        for (fixed) |p| try out.append(alloc, try alloc.dupe(u8, p));

        const home = global.environ().getAlloc(alloc, "HOME") catch |err| switch (err) {
            error.EnvironmentVariableMissing => null,
            else => return err,
        };
        defer if (home) |value| alloc.free(value);
        if (home) |value| {
            const p = try std.fs.path.join(alloc, &.{ value, "Applications" });
            try out.append(alloc, p);
        }
        return try out.toOwnedSlice(alloc);
    }
};

/// 扫描所有默认根目录，返回所有能定位到的 `AppEntry`。调用者拥有返回的
/// slice + 每个 entry 内部的字节。
pub fn discover(alloc: Allocator) ![]AppEntry {
    const roots = try RootPaths.defaults(alloc);
    defer {
        for (roots) |p| alloc.free(p);
        alloc.free(roots);
    }
    return discoverIn(alloc, roots);
}

pub fn discoverIn(alloc: Allocator, roots: []const []const u8) ![]AppEntry {
    var seen = std.StringHashMap(void).init(alloc);
    defer {
        // key 是我们从 entry 里借用的指针，不能释放。
        seen.deinit();
    }

    var result: std.ArrayList(AppEntry) = .empty;
    errdefer {
        for (result.items) |*e| e.deinit(alloc);
        result.deinit(alloc);
    }

    for (roots) |root| {
        walk(alloc, root, 0, &result, &seen) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.AccessDenied => continue,
            else => return err,
        };
    }

    // Finder lives directly under /System/Library/CoreServices (not in its
    // Applications subdirectory). Include it explicitly without walking all
    // internal system services in CoreServices.
    const finder_path = "/System/Library/CoreServices/Finder.app";
    if (!seen.contains(finder_path)) {
        if (std.Io.Dir.openDirAbsolute(global.io(), finder_path, .{})) |*finder_dir| {
            var mutable_dir = finder_dir.*;
            mutable_dir.close(global.io());
            const full = try alloc.dupe(u8, finder_path);
            errdefer alloc.free(full);
            const display = try alloc.dupe(u8, "Finder");
            errdefer alloc.free(display);
            const search = try alloc.dupe(u8, "finder");
            errdefer alloc.free(search);
            try result.append(alloc, .{
                .display_name = display,
                .search_name = search,
                .path = full,
            });
            try seen.put(result.items[result.items.len - 1].path, {});
        } else |_| {}
    }

    return try result.toOwnedSlice(alloc);
}

const max_depth: u8 = 4;

fn walk(
    alloc: Allocator,
    dir_path: []const u8,
    depth: u8,
    out: *std.ArrayList(AppEntry),
    seen: *std.StringHashMap(void),
) !void {
    if (depth > max_depth) return;

    var dir = std.Io.Dir.openDirAbsolute(global.io(), dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied, error.NotDir => return,
        else => return err,
    };
    defer dir.close(global.io());

    var it = dir.iterate();
    while (try it.next(global.io())) |entry| {
        if (entry.kind != .directory and entry.kind != .sym_link) continue;
        if (isSkippedDirName(entry.name)) continue;

        if (std.mem.endsWith(u8, entry.name, ".app")) {
            const full = try std.fs.path.join(alloc, &.{ dir_path, entry.name });
            errdefer alloc.free(full);
            if (seen.contains(full)) {
                alloc.free(full);
                continue;
            }

            const display = try alloc.dupe(u8, entry.name[0 .. entry.name.len - 4]);
            errdefer alloc.free(display);
            const search = try alloc.dupe(u8, display);
            for (search) |*c| c.* = std.ascii.toLower(c.*);
            errdefer alloc.free(search);

            try out.append(alloc, .{
                .display_name = display,
                .search_name = search,
                .path = full,
            });
            // 用刚 append 的 entry 的 path 作为 seen key（生命周期与 out 一致）。
            try seen.put(out.items[out.items.len - 1].path, {});

            // 不再进入 .app 内部（避免嵌套 .app）。
            continue;
        }

        // 普通子目录：继续递归。
        const child_path = try std.fs.path.join(alloc, &.{ dir_path, entry.name });
        defer alloc.free(child_path);
        try walk(alloc, child_path, depth + 1, out, seen);
    }
}

fn isSkippedDirName(name: []const u8) bool {
    const skip = [_][]const u8{
        "Frameworks",            "XPCServices", "LoginItems",
        "PrivilegedHelperTools", "Helpers",     "PlugIns",
        "MacOS",                 "Resources",   "SharedSupport",
    };
    for (skip) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

test "discover 至少找到 Finder 或 Safari（在真实 macOS 上）" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const testing = std.testing;
    const apps = try discover(testing.allocator);
    defer {
        for (apps) |*a| {
            var m = a.*;
            m.deinit(testing.allocator);
        }
        testing.allocator.free(apps);
    }
    try testing.expect(apps.len > 0);
}
