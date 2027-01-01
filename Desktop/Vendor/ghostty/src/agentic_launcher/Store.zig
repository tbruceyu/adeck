//! AgenticLauncher global singleton state.
//!
//! `std.Io.Mutex` protects the optional AppIndex, Ranking, and Clipboard
//! singletons used by C API callers. All allocations use Ghostty's narrow
//! process allocator accessor.

const std = @import("std");
const Allocator = std.mem.Allocator;
const global = @import("../global.zig");
const Discovery = @import("Discovery.zig");
const Ranking = @import("Ranking.zig");
const Commands = @import("Commands.zig");
const Clipboard = @import("Clipboard.zig");

var g_mutex: std.Io.Mutex = .init;
var g_app_index: ?AppIndex = null;
var g_ranking: ?Ranking.Table = null;
var g_clipboard: ?Clipboard.Store = null;

const CommandsState = enum { empty, building, ready };
const max_pending_commands: usize = 64;
/// Command completion has its own mutex so the render thread (which computes a
/// suggestion every frame) never contends with slow app-index / clipboard work
/// under the main `g_mutex`, nor with disk writes under `g_commands_io_mutex`.
var g_commands_mutex: std.Io.Mutex = .init;
var g_commands_io_mutex: std.Io.Mutex = .init;
var g_commands: ?Commands = null;
var g_commands_state: CommandsState = .empty;
var g_commands_dirty: bool = false;
var g_commands_flush_active: bool = false;
var g_pending_commands: std.ArrayList([]u8) = .empty;

/// 返回全局 allocator（复用 Ghostty 的进程级 allocator）。
pub fn allocator() Allocator {
    return global.alloc();
}

pub fn io() std.Io {
    return global.io();
}

pub fn lock() void {
    g_mutex.lockUncancelable(io());
}
pub fn unlock() void {
    g_mutex.unlock(io());
}

/// 应用索引：一次发现结果的持有者。
pub const AppIndex = struct {
    alloc: Allocator,
    entries: []Discovery.AppEntry,

    pub fn deinit(self: *AppIndex) void {
        for (self.entries) |*e| e.deinit(self.alloc);
        self.alloc.free(self.entries);
    }
};

/// 用当前系统的应用重建索引（会替换旧索引）。
/// 加锁调用；返回新索引里的 app 数量。
pub fn rebuildAppIndex() !usize {
    lock();
    defer unlock();
    return try rebuildAppIndexLocked();
}

fn rebuildAppIndexLocked() !usize {
    const alloc = allocator();
    const entries = try Discovery.discover(alloc);
    errdefer {
        for (entries) |*e| {
            var m = e.*;
            m.deinit(alloc);
        }
        alloc.free(entries);
    }
    if (g_app_index) |*old| old.deinit();
    g_app_index = .{ .alloc = alloc, .entries = entries };

    // 应用 ranking 分数到 entries。
    const table = try rankingTableLocked();
    for (g_app_index.?.entries) |*e| {
        e.ranking = Ranking.score(table.get(e.path), std.Io.Timestamp.now(io(), .real).toSeconds());
    }
    return g_app_index.?.entries.len;
}

/// 借出当前索引；调用者持锁期间保持有效。
pub fn appIndexLocked() ?*const AppIndex {
    if (g_app_index) |*idx| return idx;
    return null;
}

/// 惰性加载 ranking 表。
pub fn rankingTableLocked() !*Ranking.Table {
    if (g_ranking == null) {
        g_ranking = try Ranking.Table.load(allocator());
    }
    return &g_ranking.?;
}

/// 记录一次使用并落盘。返回新的 frecency 分数。
pub fn bumpRanking(key: []const u8) !i32 {
    lock();
    defer unlock();
    const table = try rankingTableLocked();
    const s = try table.increment(key, std.Io.Timestamp.now(io(), .real).toSeconds());
    // 落盘失败不影响返回值（只是下次启动会丢），但至少记录到日志层面。
    table.save() catch {};

    // 同步内存中的 AppEntry.ranking 字段。
    if (g_app_index) |*idx| {
        for (idx.entries) |*e| {
            if (std.mem.eql(u8, e.path, key)) {
                e.ranking = s;
                break;
            }
        }
    }
    return s;
}

pub fn rankingScore(key: []const u8) i32 {
    lock();
    defer unlock();
    const table = rankingTableLocked() catch return 0;
    return Ranking.score(table.get(key), std.Io.Timestamp.now(io(), .real).toSeconds());
}

// -------- command completion --------

/// Build the command engine off-mutex and store it globally. Any commands
/// recorded while startup warming was in flight are merged once ready.
fn commandsBuildAndStore() void {
    // Heavy work (PATH scan + shell-history parse) runs WITHOUT the mutex so
    // callers (e.g. the render thread) are never blocked on it.
    const c = Commands.build(allocator()) catch {
        g_commands_mutex.lockUncancelable(io());
        if (g_commands_state == .building) g_commands_state = .empty;
        g_commands_mutex.unlock(io());
        return;
    };
    const alloc = allocator();
    g_commands_mutex.lockUncancelable(io());
    if (g_commands) |*old| old.deinit();
    g_commands = c;
    g_commands_state = .ready;
    var applied_pending = false;
    for (g_pending_commands.items) |pending| {
        if (g_commands.?.recordInMemory(pending) catch false) {
            applied_pending = true;
        }
        alloc.free(pending);
    }
    g_pending_commands.clearRetainingCapacity();
    if (applied_pending) {
        scheduleCommandsFlushLocked();
    }
    g_commands_mutex.unlock(io());
}

fn bufferPendingCommandLocked(cmd: []const u8) void {
    if (g_pending_commands.items.len >= max_pending_commands) return;
    const trimmed = std.mem.trim(u8, cmd, " \t\r\n");
    if (trimmed.len == 0) return;
    if (std.mem.indexOfAny(u8, trimmed, "\t\n") != null) return;
    const alloc = allocator();
    const duped = alloc.dupe(u8, trimmed) catch return;
    g_pending_commands.append(alloc, duped) catch {
        alloc.free(duped);
    };
}

fn scheduleCommandsFlushLocked() void {
    g_commands_dirty = true;
    if (g_commands_flush_active) return;
    g_commands_flush_active = true;
    const t = std.Thread.spawn(.{}, commandsFlushWorker, .{}) catch {
        g_commands_flush_active = false;
        return;
    };
    t.detach();
}

/// Debounced background writer: coalesces rapid commands and performs all file
/// I/O completely outside `g_commands_mutex` so render frames never block.
fn commandsFlushWorker() void {
    while (true) {
        std.Io.sleep(io(), .fromMilliseconds(1000), .awake) catch {};

        const alloc = allocator();
        var snap: ?[]Ranking.Table.SnapshotEntry = null;
        var filename: []const u8 = "command-history.tsv";

        g_commands_mutex.lockUncancelable(io());
        if (!g_commands_dirty or g_commands == null) {
            g_commands_flush_active = false;
            g_commands_mutex.unlock(io());
            return;
        }
        g_commands_dirty = false;
        filename = g_commands.?.history.filename;
        snap = g_commands.?.history.snapshot(alloc) catch null;
        g_commands_mutex.unlock(io());

        if (snap) |entries| {
            defer Ranking.Table.freeSnapshot(alloc, entries);
            g_commands_io_mutex.lockUncancelable(io());
            defer g_commands_io_mutex.unlock(io());
            Ranking.Table.saveSnapshot(alloc, filename, entries) catch {};
        }
    }
}

/// Synchronously flush any buffered command-history updates to disk (e.g. on exit).
pub fn commandsFlush() void {
    const alloc = allocator();
    var snap: ?[]Ranking.Table.SnapshotEntry = null;
    var filename: []const u8 = "command-history.tsv";

    g_commands_mutex.lockUncancelable(io());
    if (g_commands_dirty and g_commands != null) {
        g_commands_dirty = false;
        filename = g_commands.?.history.filename;
        snap = g_commands.?.history.snapshot(alloc) catch null;
    }
    g_commands_mutex.unlock(io());

    if (snap) |entries| {
        defer Ranking.Table.freeSnapshot(alloc, entries);
        g_commands_io_mutex.lockUncancelable(io());
        defer g_commands_io_mutex.unlock(io());
        Ranking.Table.saveSnapshot(alloc, filename, entries) catch {};
    }
}

/// 同步预热命令引擎（阻塞：扫 PATH + 解析 shell 历史）。应从后台线程调用。
/// 已在构建/就绪则直接返回。
pub fn commandsWarm() void {
    g_commands_mutex.lockUncancelable(io());
    if (g_commands_state != .empty) {
        g_commands_mutex.unlock(io());
        return;
    }
    g_commands_state = .building;
    g_commands_mutex.unlock(io());
    commandsBuildAndStore();
}

/// 若尚未开始构建，则派一个一次性后台线程去构建。调用方需持 g_commands_mutex。
fn commandsEnsureWarmingLocked() void {
    if (g_commands_state != .empty) return;
    g_commands_state = .building;
    const t = std.Thread.spawn(.{}, commandsBuildAndStore, .{}) catch {
        g_commands_state = .empty;
        return;
    };
    t.detach();
}

/// 最多 `limit` 条补全。引擎未就绪时返回空 slice 并触发后台预热（不阻塞）。
/// 结果由 `alloc` 拥有，用 `Commands.freeSuggestions` 释放。
pub fn commandsSuggest(alloc: Allocator, prefix: []const u8, limit: usize) ![]Commands.Suggestion {
    g_commands_mutex.lockUncancelable(io());
    defer g_commands_mutex.unlock(io());
    if (g_commands_state != .ready) {
        commandsEnsureWarmingLocked();
        return try alloc.alloc(Commands.Suggestion, 0);
    }
    return try g_commands.?.suggest(alloc, prefix, limit);
}

/// Search history using the shared command engine under its mutex.
pub fn commandsHistory(alloc: Allocator, query: []const u8, limit: usize) ![]Commands.Suggestion {
    g_commands_mutex.lockUncancelable(io());
    // History pages load on a background thread and must wait for startup warming.
    while (g_commands_state == .building) {
        g_commands_mutex.unlock(io());
        std.Io.sleep(io(), .fromMilliseconds(10), .awake) catch {};
        g_commands_mutex.lockUncancelable(io());
    }
    defer g_commands_mutex.unlock(io());
    if (g_commands_state != .ready) {
        commandsEnsureWarmingLocked();
        return try alloc.alloc(Commands.Suggestion, 0);
    }
    return try g_commands.?.historySearch(alloc, query, limit);
}

/// Return the best completion once the shared command engine is ready.
pub fn commandsSuggestOne(alloc: Allocator, prefix: []const u8) !?[]const u8 {
    g_commands_mutex.lockUncancelable(io());
    defer g_commands_mutex.unlock(io());
    if (g_commands_state != .ready) {
        commandsEnsureWarmingLocked();
        return null;
    }
    return try g_commands.?.suggestOne(alloc, prefix);
}

/// Record a command execution in memory and schedule an async debounced flush.
/// Commands executed before startup warming completes are buffered and merged.
pub fn commandsRecord(cmd: []const u8) void {
    g_commands_mutex.lockUncancelable(io());
    defer g_commands_mutex.unlock(io());
    if (g_commands_state != .ready) {
        bufferPendingCommandLocked(cmd);
        commandsEnsureWarmingLocked();
        return;
    }
    if (g_commands.?.recordInMemory(cmd) catch false) {
        scheduleCommandsFlushLocked();
    }
}

/// Clear all global singleton state for tests.
pub fn resetForTesting() void {
    lock();
    defer unlock();
    if (g_app_index) |*idx| {
        idx.deinit();
        g_app_index = null;
    }
    if (g_ranking) |*r| {
        r.deinit();
        g_ranking = null;
    }
    {
        const alloc = allocator();
        g_commands_mutex.lockUncancelable(io());
        defer g_commands_mutex.unlock(io());
        if (g_commands) |*c| {
            c.deinit();
            g_commands = null;
        }
        for (g_pending_commands.items) |pending| alloc.free(pending);
        g_pending_commands.deinit(alloc);
        g_pending_commands = .empty;
        g_commands_dirty = false;
        g_commands_state = .empty;
    }
    if (g_clipboard) |*cb| {
        cb.close();
        g_clipboard = null;
    }
}

// -------- clipboard --------

/// 打开剪贴板 store（幂等：已存在则更新 limits）。
pub fn clipboardInit(limits: Clipboard.Limits) !void {
    lock();
    defer unlock();
    if (g_clipboard) |*cb| {
        try cb.setLimits(limits);
        return;
    }
    g_clipboard = try Clipboard.Store.open(allocator(), limits);
}

pub fn clipboardSetLimits(limits: Clipboard.Limits) !void {
    lock();
    defer unlock();
    if (g_clipboard == null) {
        g_clipboard = try Clipboard.Store.open(allocator(), limits);
        return;
    }
    try g_clipboard.?.setLimits(limits);
}

/// 借出剪贴板 store。加锁调用；返回 null 表示尚未 init。
pub fn clipboardLocked() ?*Clipboard.Store {
    if (g_clipboard) |*cb| return cb;
    return null;
}

test {
    _ = allocator;
}
