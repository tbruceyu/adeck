//! Shared command completion engine.
//!
//! Serves both the AgenticLauncher input box (top-N suggestions) and terminal
//! inline autosuggestion (single best suffix on the render hot path):
//!
//!   - Catalog: sorted executable names from `$PATH` + common shell builtins
//!     (binary-searched by case-insensitive prefix).
//!   - History: bounded LRU of full commands (`max_history_entries`), persisted
//!     per-bundle to `command-history.tsv` via async debounced snapshots so disk
//!     I/O never blocks the render thread.
//!   - Seed: read-only commands parsed from OS shell history (zsh/bash/fish),
//!     sorted by recency descending.
//!
//! Not thread-safe: callers must hold `Store`'s command mutex. Heavy startup
//! work (`build`) runs off-mutex in `Store.commandsWarm`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Ranking = @import("Ranking.zig");
const global = @import("../global.zig");
const compat_file = @import("../lib/compat/file.zig");

const Commands = @This();

pub const Source = enum { history, path };

/// 一条补全建议。`command` 由结果 allocator 拥有，调用方负责释放
/// （见 `freeSuggestions`）。
pub const Suggestion = struct {
    command: []const u8,
    source: Source,
};

alloc: Allocator,
/// Deduplicated command names (`$PATH` basenames + builtins). Owned.
catalog: [][]const u8,
/// True when `catalog` is sorted with `lessThanIgnoreCase` so prefix lookups
/// can binary-search in O(log N).
catalog_sorted: bool = false,
/// Live persisted command history, keyed by full command line.
history: Ranking.Table,
/// Commands seeded from OS shell history files, sorted by recency descending. Owned.
seed: []SeedEntry,
/// Monotonically incremented whenever `history` mutates, invalidating `suggest_cache`.
generation: u64 = 0,
/// Small ring cache for repeated render-frame `suggestOne` lookups.
suggest_cache: SuggestOneCache = .{},

const SeedEntry = struct {
    command: []const u8, // owned
    /// Higher means more recently used (monotonically increasing during parse).
    recency: u64,
};

const suggest_cache_capacity: usize = 16;

const SuggestOneCache = struct {
    const Slot = struct {
        occupied: bool = false,
        generation: u64 = 0,
        prefix: ?[]u8 = null,
        result: ?[]u8 = null,
    };

    slots: [suggest_cache_capacity]Slot = @splat(.{}),
    next_slot: usize = 0,

    fn deinit(self: *SuggestOneCache, alloc: Allocator) void {
        for (&self.slots) |*slot| {
            if (slot.prefix) |p| alloc.free(p);
            if (slot.result) |r| alloc.free(r);
            slot.* = .{};
        }
        self.next_slot = 0;
    }

    fn lookup(self: *const SuggestOneCache, prefix: []const u8, generation: u64) ?(?[]const u8) {
        for (&self.slots) |*slot| {
            if (!slot.occupied or slot.generation != generation) continue;
            const stored = slot.prefix orelse continue;
            if (std.mem.eql(u8, stored, prefix)) {
                return slot.result;
            }
        }
        return null;
    }

    fn store(
        self: *SuggestOneCache,
        alloc: Allocator,
        prefix: []const u8,
        result: ?[]const u8,
        generation: u64,
    ) void {
        // Avoid caching arbitrarily huge pasted prompts.
        if (prefix.len > 256) return;
        const duped_prefix = alloc.dupe(u8, prefix) catch return;
        const duped_result: ?[]u8 = if (result) |r|
            (alloc.dupe(u8, r) catch {
                alloc.free(duped_prefix);
                return;
            })
        else
            null;

        const slot = &self.slots[self.next_slot];
        if (slot.prefix) |old| alloc.free(old);
        if (slot.result) |old| alloc.free(old);
        slot.* = .{
            .occupied = true,
            .generation = generation,
            .prefix = duped_prefix,
            .result = duped_result,
        };
        self.next_slot = (self.next_slot + 1) % suggest_cache_capacity;
    }
};

const ShellKind = enum { zsh, bash, fish };

/// Maximum distinct commands retained in live `command-history.tsv`.
pub const max_history_entries: usize = 10_000;
const prune_hysteresis: usize = 128;

/// 不会出现在 `$PATH` 但确实可执行的常见 builtins（对齐 ALCommandDetector.swift）。
const builtins = [_][]const u8{
    "cd",      "export", "source", "alias",   "unalias", "unset",
    "set",     "pushd",  "popd",   "dirs",    "env",     "exec",
    "eval",    "echo",   "printf", "pwd",     "kill",    "jobs",
    "fg",      "bg",     "wait",   "history", "which",   "type",
    "command", "trap",   "read",   "let",     "local",   "return",
    "exit",
};

/// history seed 每个文件最多保留的（去重后）命令数上限。
const seed_cap = 2000;

// =====================================================================
// lifecycle
// =====================================================================

/// Build the full engine (PATH scan + shell history parse + persisted history load).
/// Slow; call from a background thread.
pub fn build(alloc: Allocator) !Commands {
    const catalog = try buildCatalog(alloc);
    errdefer freeStrings(alloc, catalog);

    var history = Ranking.Table.loadNamed(alloc, "command-history.tsv") catch
        Ranking.Table.initNamed(alloc, "command-history.tsv");
    errdefer history.deinit();
    try sanitizeHistoryTable(alloc, &history);
    history.pruneOldest(max_history_entries);

    const seed = loadSeed(alloc) catch try alloc.alloc(SeedEntry, 0);

    return .{
        .alloc = alloc,
        .catalog = catalog,
        .catalog_sorted = true,
        .history = history,
        .seed = seed,
    };
}

pub fn deinit(self: *Commands) void {
    self.suggest_cache.deinit(self.alloc);
    freeStrings(self.alloc, self.catalog);
    self.history.deinit();
    for (self.seed) |e| self.alloc.free(e.command);
    self.alloc.free(self.seed);
}

// =====================================================================
// public API
// =====================================================================

/// 返回最多 `limit` 条补全，实时 history 优先、其次 seed、最后 catalog，
/// 跨档去重。每条 `command` 由 `alloc` 拥有。
pub fn suggest(
    self: *Commands,
    alloc: Allocator,
    prefix_raw: []const u8,
    limit: usize,
) ![]Suggestion {
    var results: std.ArrayList(Suggestion) = .empty;
    errdefer {
        for (results.items) |s| alloc.free(s.command);
        results.deinit(alloc);
    }

    const prefix = std.mem.trimStart(u8, prefix_raw, " \t");
    if (prefix.len == 0 or limit == 0) return results.toOwnedSlice(alloc);

    var cands: std.ArrayList(Candidate) = .empty;
    defer cands.deinit(alloc);
    try self.gatherCandidates(alloc, prefix, &cands, false);
    std.mem.sort(Candidate, cands.items, {}, candLess);

    var seen = std.StringHashMap(void).init(alloc);
    defer seen.deinit();

    for (cands.items) |c| {
        if (results.items.len >= limit) break;
        if ((seen.getOrPut(c.cmd) catch continue).found_existing) continue;
        const owned = try alloc.dupe(u8, c.cmd);
        errdefer alloc.free(owned);
        try results.append(alloc, .{ .command = owned, .source = c.src });
    }

    return results.toOwnedSlice(alloc);
}

/// Browse recorded and imported shell history without PATH command candidates.
pub fn historySearch(
    self: *Commands,
    alloc: Allocator,
    query: []const u8,
    limit: usize,
) ![]Suggestion {
    var results: std.ArrayList(Suggestion) = .empty;
    errdefer {
        for (results.items) |s| alloc.free(s.command);
        results.deinit(alloc);
    }
    var cands: std.ArrayList(Candidate) = .empty;
    defer cands.deinit(alloc);
    var it = self.history.map.iterator();
    while (it.next()) |kv| {
        if (indexOfIgnoreCase(kv.key_ptr.*, query) != null)
            try cands.append(alloc, .{ .cmd = kv.key_ptr.*, .tier = 0, .rank = kv.value_ptr.last_used, .src = .history });
    }
    for (self.seed) |e| {
        if (indexOfIgnoreCase(e.command, query) != null)
            try cands.append(alloc, .{ .cmd = e.command, .tier = 1, .rank = @intCast(e.recency), .src = .history });
    }
    std.mem.sort(Candidate, cands.items, {}, candLess);
    var seen = std.StringHashMap(void).init(alloc);
    defer seen.deinit();
    for (cands.items) |c| {
        if (results.items.len >= limit) break;
        if ((try seen.getOrPut(c.cmd)).found_existing) continue;
        const owned = try alloc.dupe(u8, c.cmd);
        errdefer alloc.free(owned);
        try results.append(alloc, .{ .command = owned, .source = .history });
    }
    return results.toOwnedSlice(alloc);
}

/// Return the single best completion with a non-empty suffix for terminal inline
/// ghost text. Uses a small per-generation prefix cache and short-circuits by
/// tier (history -> seed -> binary-searched catalog) to keep render frames fast.
pub fn suggestOne(self: *Commands, alloc: Allocator, prefix: []const u8) !?[]const u8 {
    if (prefix.len == 0) return null;

    if (self.suggest_cache.lookup(prefix, self.generation)) |cached| {
        return if (cached) |cmd| try alloc.dupe(u8, cmd) else null;
    }

    // Tier 0: live persisted history (always outranks seed and catalog).
    var best: ?Candidate = null;
    var it = self.history.map.iterator();
    while (it.next()) |kv| {
        best = better(
            best,
            .{ .cmd = kv.key_ptr.*, .tier = 0, .rank = kv.value_ptr.last_used, .src = .history },
            prefix,
        );
    }

    // Tier 1: shell history seed (sorted by recency desc, outranks catalog).
    if (best == null) {
        for (self.seed) |e| {
            const rank: i64 = @intCast(e.recency);
            if (best) |cur| {
                if (rank < cur.rank) break;
            }
            best = better(best, .{ .cmd = e.command, .tier = 1, .rank = rank, .src = .history }, prefix);
        }
    }

    // Tier 2: PATH + builtins catalog (binary-searched when sorted).
    if (best == null) {
        if (self.catalog_sorted) {
            const start = lowerBoundIgnoreCase(self.catalog, prefix);
            for (self.catalog[start..]) |name| {
                if (!startsWithIgnoreCase(name, prefix)) break;
                best = better(best, .{ .cmd = name, .tier = 2, .rank = 0, .src = .path }, prefix);
            }
        } else {
            for (self.catalog) |name| {
                best = better(best, .{ .cmd = name, .tier = 2, .rank = 0, .src = .path }, prefix);
            }
        }
    }

    const chosen: ?[]const u8 = if (best) |b| b.cmd else null;
    self.suggest_cache.store(self.alloc, prefix, chosen, self.generation);
    return if (chosen) |cmd| try alloc.dupe(u8, cmd) else null;
}

/// Remove bracketed-paste framing at command boundaries without altering
/// legitimate shell syntax inside a command. Mirrors `ALCommandText.normalized`.
pub fn normalizeCommand(raw: []const u8) []const u8 {
    const ws = " \t\r\n";
    var result = std.mem.trim(u8, raw, ws);
    var opening_count: usize = 0;
    var closing_count: usize = 0;

    const opening_markers = [_][]const u8{ "\x1b[200~", "[200~" };
    const closing_markers = [_][]const u8{ "\x1b[201~", "[201~" };

    while (true) {
        var matched = false;
        for (opening_markers) |marker| {
            if (std.mem.startsWith(u8, result, marker)) {
                result = std.mem.trim(u8, result[marker.len..], ws);
                opening_count += 1;
                matched = true;
                break;
            }
        }
        if (!matched) break;
    }

    while (true) {
        var matched = false;
        for (closing_markers) |marker| {
            const allow = opening_count > 0 or marker[0] == '\x1b';
            if (allow and std.mem.endsWith(u8, result, marker)) {
                result = std.mem.trim(u8, result[0 .. result.len - marker.len], ws);
                closing_count += 1;
                matched = true;
                break;
            }
        }
        if (!matched) break;
    }

    // When zsh consumes `\x1b[201` of `\x1b[201~` as an unbound prefix, only
    // the trailing `~` remains. Strip at most one trailing `~` per unmatched
    // opening marker so legitimate trailing tildes like `cd ~` stay intact.
    var unmatched_openings: usize = if (opening_count > closing_count) opening_count - closing_count else 0;
    while (unmatched_openings > 0 and result.len > 0 and result[result.len - 1] == '~') {
        result = std.mem.trim(u8, result[0 .. result.len - 1], ws);
        unmatched_openings -= 1;
    }

    return result;
}

/// Rewrite any persisted history keys that carry bracketed-paste framing,
/// merging counts and keeping the newest timestamp when a clean key already exists.
fn sanitizeHistoryTable(alloc: Allocator, history: *Ranking.Table) !void {
    const DirtyItem = struct {
        old_key: []const u8,
        entry: Ranking.Entry,
    };
    var dirty: std.ArrayList(DirtyItem) = .empty;
    defer dirty.deinit(alloc);

    var it = history.map.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const clean = normalizeCommand(key);
        if (!std.mem.eql(u8, clean, key)) {
            try dirty.append(alloc, .{ .old_key = key, .entry = kv.value_ptr.* });
        }
    }

    for (dirty.items) |item| {
        const removed = history.map.fetchRemove(item.old_key) orelse continue;
        defer history.alloc.free(removed.key);

        const clean = normalizeCommand(removed.key);
        if (clean.len == 0) continue;
        if (std.mem.indexOfAny(u8, clean, "\t\n") != null) continue;

        const gop = try history.map.getOrPut(clean);
        if (gop.found_existing) {
            gop.value_ptr.count +|= item.entry.count;
            if (item.entry.last_used > gop.value_ptr.last_used) {
                gop.value_ptr.last_used = item.entry.last_used;
            }
        } else {
            errdefer _ = history.map.remove(clean);
            gop.key_ptr.* = try history.alloc.dupe(u8, clean);
            gop.value_ptr.* = item.entry;
        }
    }
}

/// Update in-memory command history without performing disk I/O.
/// Returns true if the history table changed.
pub fn recordInMemory(self: *Commands, cmd_raw: []const u8) !bool {
    const cmd = normalizeCommand(cmd_raw);
    if (cmd.len == 0) return false;
    if (std.mem.indexOfAny(u8, cmd, "\t\n") != null) return false;
    _ = try self.history.increment(cmd, std.Io.Timestamp.now(global.io(), .real).toSeconds());
    if (self.history.map.count() > max_history_entries + prune_hysteresis) {
        self.history.pruneOldest(max_history_entries);
    }
    self.generation +%= 1;
    return true;
}

/// Record one command execution and persist synchronously (used by direct callers/tests).
pub fn record(self: *Commands, cmd_raw: []const u8) !void {
    if (try self.recordInMemory(cmd_raw)) {
        self.history.save() catch {};
    }
}

/// 释放 `suggest` 返回的结果。
pub fn freeSuggestions(alloc: Allocator, list: []Suggestion) void {
    for (list) |s| alloc.free(s.command);
    alloc.free(list);
}

// =====================================================================
// candidate ranking
// =====================================================================

const Candidate = struct {
    cmd: []const u8,
    tier: u8, // 0 = 实时 history，1 = seed，2 = catalog
    rank: i64, // 档内排序：history/seed 用 recency，catalog 恒 0（按字母）
    src: Source,
};

/// 收集所有 prefix 命中的候选。`strict` 为 true 时要求候选严格长于 prefix。
fn gatherCandidates(
    self: *Commands,
    alloc: Allocator,
    prefix: []const u8,
    out: *std.ArrayList(Candidate),
    strict: bool,
) !void {
    var it = self.history.map.iterator();
    while (it.next()) |kv| {
        if (matches(kv.key_ptr.*, prefix, strict))
            try out.append(alloc, .{ .cmd = kv.key_ptr.*, .tier = 0, .rank = kv.value_ptr.last_used, .src = .history });
    }
    for (self.seed) |e| {
        if (matches(e.command, prefix, strict))
            try out.append(alloc, .{ .cmd = e.command, .tier = 1, .rank = @intCast(e.recency), .src = .history });
    }
    if (self.catalog_sorted) {
        const start = lowerBoundIgnoreCase(self.catalog, prefix);
        for (self.catalog[start..]) |name| {
            if (!startsWithIgnoreCase(name, prefix)) break;
            if (matches(name, prefix, strict))
                try out.append(alloc, .{ .cmd = name, .tier = 2, .rank = 0, .src = .path });
        }
    } else {
        for (self.catalog) |name| {
            if (matches(name, prefix, strict))
                try out.append(alloc, .{ .cmd = name, .tier = 2, .rank = 0, .src = .path });
        }
    }
}

fn matches(cmd: []const u8, prefix: []const u8, strict: bool) bool {
    if (strict and cmd.len <= prefix.len) return false;
    return startsWithIgnoreCase(cmd, prefix);
}

/// 若 `c` 命中 prefix、有严格后缀，且排序优于 `cur`，返回 `c`，否则返回 `cur`。
fn better(cur: ?Candidate, c: Candidate, prefix: []const u8) ?Candidate {
    if (!matches(c.cmd, prefix, true)) return cur;
    if (cur == null) return c;
    return if (candLess({}, c, cur.?)) c else cur;
}

fn candLess(_: void, a: Candidate, b: Candidate) bool {
    if (a.tier != b.tier) return a.tier < b.tier;
    if (a.tier == 2) return std.mem.lessThan(u8, a.cmd, b.cmd); // catalog: 字母序
    if (a.rank != b.rank) return a.rank > b.rank; // history/seed: recency 降序
    return std.mem.lessThan(u8, a.cmd, b.cmd);
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i <= haystack.len - needle.len) : (i += 1) {
        if (startsWithIgnoreCase(haystack[i..], needle)) return i;
    }
    return null;
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    for (haystack[0..prefix.len], prefix) |h, p| {
        if (std.ascii.toLower(h) != std.ascii.toLower(p)) return false;
    }
    return true;
}

// =====================================================================
// catalog build
// =====================================================================

fn buildCatalog(alloc: Allocator) ![][]const u8 {
    var set = std.StringHashMap(void).init(alloc);
    defer set.deinit();
    errdefer {
        var it = set.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
    }

    for (builtins) |b| try putName(alloc, &set, b);

    const path = global.environ().getAlloc(alloc, "PATH") catch null;
    defer if (path) |value| alloc.free(value);
    if (path) |value| {
        var dirs = std.mem.splitScalar(u8, value, ':');
        while (dirs.next()) |dir| {
            if (dir.len == 0) continue;
            var d = std.Io.Dir.openDirAbsolute(global.io(), dir, .{ .iterate = true }) catch continue;
            defer d.close(global.io());
            var it = d.iterate();
            while (it.next(global.io()) catch null) |entry| {
                if (entry.kind == .directory) continue;
                try putName(alloc, &set, entry.name);
            }
        }
    }

    // 转移 key 所有权到最终 slice（set.deinit 不释放 key）。
    var list = try alloc.alloc([]const u8, set.count());
    errdefer alloc.free(list);
    var i: usize = 0;
    var kit = set.keyIterator();
    while (kit.next()) |k| : (i += 1) list[i] = k.*;

    std.mem.sort([]const u8, list, {}, lessThanIgnoreCase);
    return list;
}

fn putName(alloc: Allocator, set: *std.StringHashMap(void), name: []const u8) !void {
    if (name.len == 0) return;
    if (set.contains(name)) return;
    const owned = try alloc.dupe(u8, name);
    errdefer alloc.free(owned);
    try set.put(owned, {});
}

fn compareIgnoreCase(a: []const u8, b: []const u8) std.math.Order {
    const n = @min(a.len, b.len);
    for (a[0..n], b[0..n]) |ca, cb| {
        const la = std.ascii.toLower(ca);
        const lb = std.ascii.toLower(cb);
        if (la != lb) return std.math.order(la, lb);
    }
    return std.math.order(a.len, b.len);
}

fn lessThanIgnoreCase(_: void, a: []const u8, b: []const u8) bool {
    const ci = compareIgnoreCase(a, b);
    if (ci != .eq) return ci == .lt;
    return std.mem.lessThan(u8, a, b);
}

fn lowerBoundIgnoreCase(sorted: []const []const u8, prefix: []const u8) usize {
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (compareIgnoreCase(sorted[mid], prefix) == .lt) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

fn freeStrings(alloc: Allocator, list: [][]const u8) void {
    for (list) |s| alloc.free(s);
    alloc.free(list);
}

// =====================================================================
// shell-history seed
// =====================================================================

fn loadSeed(alloc: Allocator) ![]SeedEntry {
    const home = global.environ().getAlloc(alloc, "HOME") catch
        return alloc.alloc(SeedEntry, 0);
    defer alloc.free(home);

    // cmd -> entries 里的下标；去重时保留最新的 recency。
    var seen = std.StringHashMap(usize).init(alloc);
    defer seen.deinit();

    var entries: std.ArrayList(SeedEntry) = .empty;
    errdefer {
        for (entries.items) |e| alloc.free(e.command);
        entries.deinit(alloc);
    }

    var counter: u64 = 0;
    const files = [_]struct { rel: []const u8, kind: ShellKind }{
        .{ .rel = ".zsh_history", .kind = .zsh },
        .{ .rel = ".bash_history", .kind = .bash },
        .{ .rel = ".local/share/fish/fish_history", .kind = .fish },
    };
    for (files) |f| {
        const path = try std.fs.path.join(alloc, &.{ home, f.rel });
        defer alloc.free(path);
        parseHistoryFile(alloc, path, f.kind, &seen, &entries, &counter) catch {};
    }

    std.mem.sort(SeedEntry, entries.items, {}, seedMoreRecent);
    if (entries.items.len > seed_cap) {
        for (entries.items[seed_cap..]) |e| alloc.free(e.command);
        entries.shrinkRetainingCapacity(seed_cap);
    }
    return entries.toOwnedSlice(alloc);
}

fn parseHistoryFile(
    alloc: Allocator,
    path: []const u8,
    kind: ShellKind,
    seen: *std.StringHashMap(usize),
    entries: *std.ArrayList(SeedEntry),
    counter: *u64,
) !void {
    const file = std.Io.Dir.openFileAbsolute(global.io(), path, .{}) catch return; // A missing history file is expected.
    defer file.close(global.io());
    const contents = compat_file.readToEndAlloc(file, alloc, 8 * 1024 * 1024) catch return;
    defer alloc.free(contents);

    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        const cmd_raw = extractCommand(kind, line) orelse continue;
        const cmd = normalizeCommand(cmd_raw);
        if (cmd.len == 0) continue;
        if (std.mem.indexOfScalar(u8, cmd, '\t') != null) continue;
        counter.* += 1;
        try addSeed(alloc, seen, entries, cmd, counter.*);
    }
}

fn extractCommand(kind: ShellKind, line: []const u8) ?[]const u8 {
    switch (kind) {
        .zsh => {
            // 扩展格式：": <ts>:<dur>;<cmd>"。命令里可能含 ';'，取第一个 ';' 之后。
            if (line.len > 0 and line[0] == ':') {
                const semi = std.mem.indexOfScalar(u8, line, ';') orelse return line;
                return line[semi + 1 ..];
            }
            return line;
        },
        .bash => {
            // 时间戳行形如 "#1700000000"，跳过。
            if (line.len > 0 and line[0] == '#') return null;
            return line;
        },
        .fish => {
            // "- cmd: <command>"，其它（when:/paths:）忽略。
            const t = std.mem.trimStart(u8, line, " ");
            const marker = "- cmd: ";
            if (std.mem.startsWith(u8, t, marker)) return t[marker.len..];
            return null;
        },
    }
}

fn addSeed(
    alloc: Allocator,
    seen: *std.StringHashMap(usize),
    entries: *std.ArrayList(SeedEntry),
    cmd: []const u8,
    recency: u64,
) !void {
    if (seen.getPtr(cmd)) |idx| {
        entries.items[idx.*].recency = recency;
        return;
    }
    const owned = try alloc.dupe(u8, cmd);
    errdefer alloc.free(owned);
    try entries.append(alloc, .{ .command = owned, .recency = recency });
    // key 复用 entries.command 的内存（seen 不拥有 key）。
    try seen.put(owned, entries.items.len - 1);
}

fn seedMoreRecent(_: void, a: SeedEntry, b: SeedEntry) bool {
    return a.recency > b.recency;
}

// =====================================================================
// tests
// =====================================================================

fn testDupeStrings(alloc: Allocator, items: []const []const u8) ![][]const u8 {
    const list = try alloc.alloc([]const u8, items.len);
    for (items, 0..) |s, i| list[i] = try alloc.dupe(u8, s);
    return list;
}

test "startsWithIgnoreCase" {
    try std.testing.expect(startsWithIgnoreCase("Git", "gi"));
    try std.testing.expect(startsWithIgnoreCase("git", "GIT"));
    try std.testing.expect(!startsWithIgnoreCase("go", "git"));
    try std.testing.expect(startsWithIgnoreCase("anything", ""));
}

test "suggest: history ranks above catalog and dedups" {
    const alloc = std.testing.allocator;
    var c: Commands = .{
        .alloc = alloc,
        .catalog = try testDupeStrings(alloc, &.{ "git", "grep", "go" }),
        .history = Ranking.Table.initNamed(alloc, "test-command-history.tsv"),
        .seed = try alloc.alloc(SeedEntry, 0),
    };
    defer c.deinit();

    _ = try c.history.increment("git status", 900);
    _ = try c.history.increment("git push", 1000);

    const res = try c.suggest(alloc, "git", 10);
    defer freeSuggestions(alloc, res);

    // history 里两条（recency 降序）在前，其后是 catalog 的 "git"。
    try std.testing.expect(res.len >= 3);
    try std.testing.expectEqualStrings("git push", res[0].command);
    try std.testing.expectEqualStrings("git status", res[1].command);
    try std.testing.expectEqual(Source.history, res[0].source);
    // "git" 只应出现一次（不因 catalog 重复）。
    var git_count: usize = 0;
    for (res) |s| if (std.mem.eql(u8, s.command, "git")) {
        git_count += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), git_count);
}

test "historySearch: browse, substring search, dedup and limit exclude catalog" {
    const alloc = std.testing.allocator;
    var c: Commands = .{
        .alloc = alloc,
        .catalog = try testDupeStrings(alloc, &.{"catalog-only"}),
        .history = Ranking.Table.initNamed(alloc, "test-command-history.tsv"),
        .seed = try alloc.alloc(SeedEntry, 2),
    };
    c.seed[0] = .{ .command = try alloc.dupe(u8, "git status"), .recency = 2 };
    c.seed[1] = .{ .command = try alloc.dupe(u8, "docker ps"), .recency = 1 };
    defer c.deinit();
    _ = try c.history.increment("git status", 900);
    _ = try c.history.increment("git push", 1000);

    const all = try c.historySearch(alloc, "", 10);
    defer freeSuggestions(alloc, all);
    try std.testing.expectEqual(@as(usize, 3), all.len);
    try std.testing.expectEqualStrings("git push", all[0].command);
    try std.testing.expectEqualStrings("git status", all[1].command);
    try std.testing.expectEqualStrings("docker ps", all[2].command);

    const filtered = try c.historySearch(alloc, "STATUS", 1);
    defer freeSuggestions(alloc, filtered);
    try std.testing.expectEqual(@as(usize, 1), filtered.len);
    try std.testing.expectEqualStrings("git status", filtered[0].command);
    const limited = try c.historySearch(alloc, "", 1);
    defer freeSuggestions(alloc, limited);
    try std.testing.expectEqual(@as(usize, 1), limited.len);
    const empty = try c.historySearch(alloc, "catalog-only", 10);
    defer freeSuggestions(alloc, empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "suggest: limit is respected" {
    const alloc = std.testing.allocator;
    var c: Commands = .{
        .alloc = alloc,
        .catalog = try testDupeStrings(alloc, &.{ "gita", "gitb", "gitc", "gitd" }),
        .history = Ranking.Table.initNamed(alloc, "test-command-history.tsv"),
        .seed = try alloc.alloc(SeedEntry, 0),
    };
    defer c.deinit();

    const res = try c.suggest(alloc, "git", 2);
    defer freeSuggestions(alloc, res);
    try std.testing.expectEqual(@as(usize, 2), res.len);
}

test "suggestOne: needs a strict suffix, prefers recent history" {
    const alloc = std.testing.allocator;
    var c: Commands = .{
        .alloc = alloc,
        .catalog = try testDupeStrings(alloc, &.{"git"}),
        .history = Ranking.Table.initNamed(alloc, "test-command-history.tsv"),
        .seed = try alloc.alloc(SeedEntry, 0),
    };
    defer c.deinit();

    _ = try c.history.increment("git commit -m wip", 1000);

    // 完整输入等于某候选（"git"）时，catalog 的 "git" 无严格后缀，
    // 但 history 的 "git commit ..." 有后缀，应命中它。
    const one = (try c.suggestOne(alloc, "git c")).?;
    defer alloc.free(one);
    try std.testing.expectEqualStrings("git commit -m wip", one);

    // 无匹配。
    try std.testing.expectEqual(@as(?[]const u8, null), try c.suggestOne(alloc, "zzz"));

    // Input equal to the longest candidate has no strict suffix -> no suggestion.
    try std.testing.expectEqual(@as(?[]const u8, null), try c.suggestOne(alloc, "git commit -m wip"));
}

test "extractCommand parses each shell format" {
    try std.testing.expectEqualStrings(
        "ls -la",
        extractCommand(.zsh, ": 1700000000:0;ls -la").?,
    );
    try std.testing.expectEqualStrings("plain cmd", extractCommand(.zsh, "plain cmd").?);
    try std.testing.expectEqual(@as(?[]const u8, null), extractCommand(.bash, "#1700000000"));
    try std.testing.expectEqualStrings("make build", extractCommand(.bash, "make build").?);
    try std.testing.expectEqualStrings("echo hi", extractCommand(.fish, "- cmd: echo hi").?);
    try std.testing.expectEqual(@as(?[]const u8, null), extractCommand(.fish, "  when: 1700000000"));
}

test "suggestOne caches repeated prefixes, invalidates on recordInMemory, and binary-searches sorted catalog" {
    const alloc = std.testing.allocator;
    const raw_catalog = try testDupeStrings(alloc, &.{ "Zebra", "git-lfs", "GitHub", "cargo", "alpha" });
    std.mem.sort([]const u8, raw_catalog, {}, lessThanIgnoreCase);

    var c: Commands = .{
        .alloc = alloc,
        .catalog = raw_catalog,
        .catalog_sorted = true,
        .history = Ranking.Table.initNamed(alloc, "test-command-cache.tsv"),
        .seed = try alloc.alloc(SeedEntry, 2),
    };
    c.seed[0] = .{ .command = try alloc.dupe(u8, "cargo test --release"), .recency = 20 };
    c.seed[1] = .{ .command = try alloc.dupe(u8, "cargo build"), .recency = 10 };
    defer c.deinit();

    // Catalog binary search finds case-insensitive prefix match ("GitHub" / "git-lfs").
    {
        const cat_hit = (try c.suggestOne(alloc, "GIT")).?;
        defer alloc.free(cat_hit);
        try std.testing.expectEqualStrings("GitHub", cat_hit);
    }

    // Seed short-circuits ahead of catalog and picks highest recency.
    {
        const seed_hit = (try c.suggestOne(alloc, "car")).?;
        defer alloc.free(seed_hit);
        try std.testing.expectEqualStrings("cargo test --release", seed_hit);
    }

    // Repeated lookup hits the generation-keyed prefix cache.
    {
        const cached_hit = (try c.suggestOne(alloc, "car")).?;
        defer alloc.free(cached_hit);
        try std.testing.expectEqualStrings("cargo test --release", cached_hit);
        try std.testing.expect(c.suggest_cache.lookup("car", c.generation) != null);
    }

    // recordInMemory bumps generation, invalidating cached "car" so Tier 0 history wins.
    const changed = try c.recordInMemory("cargo clippy --all-targets");
    try std.testing.expect(changed);
    try std.testing.expect(c.suggest_cache.lookup("car", c.generation) == null);
    {
        const hist_hit = (try c.suggestOne(alloc, "car")).?;
        defer alloc.free(hist_hit);
        try std.testing.expectEqualStrings("cargo clippy --all-targets", hist_hit);
    }

    // Cached misses also invalidate cleanly when a matching command is recorded.
    try std.testing.expectEqual(@as(?[]const u8, null), try c.suggestOne(alloc, "xyzz"));
    _ = try c.recordInMemory("xyzzy-tool --help");
    {
        const now_hit = (try c.suggestOne(alloc, "xyzz")).?;
        defer alloc.free(now_hit);
        try std.testing.expectEqualStrings("xyzzy-tool --help", now_hit);
    }
}

test "normalizeCommand strips bracketed-paste framing including zsh trailing tilde" {
    try std.testing.expectEqualStrings("echo hello", normalizeCommand("\x1b[200~echo hello\x1b[201~"));
    try std.testing.expectEqualStrings("echo hello", normalizeCommand("[200~echo hello[201~"));
    try std.testing.expectEqualStrings("echo hello", normalizeCommand("[200~echo hello~"));
    try std.testing.expectEqualStrings("echo hello", normalizeCommand("[200~[200~echo hello~~"));
    try std.testing.expectEqualStrings("echo hello", normalizeCommand("[200~echo hello"));
    try std.testing.expectEqualStrings("echo hello", normalizeCommand("echo hello\x1b[201~"));
    try std.testing.expectEqualStrings("cd ~", normalizeCommand("[200~cd ~~"));
    try std.testing.expectEqualStrings("cd ~", normalizeCommand("[200~cd ~[201~"));
    try std.testing.expectEqualStrings("cd ~/project", normalizeCommand("cd ~/project"));
    try std.testing.expectEqualStrings("echo ~", normalizeCommand("echo ~"));
    try std.testing.expectEqualStrings("echo value[201~", normalizeCommand("echo value[201~"));
    try std.testing.expectEqualStrings("", normalizeCommand("[200~ ~"));
    try std.testing.expectEqualStrings("", normalizeCommand("\x1b[200~ \x1b[201~"));
}

test "sanitizeHistoryTable and recordInMemory normalize polluted entries" {
    const alloc = std.testing.allocator;
    var history = Ranking.Table.initNamed(alloc, "test-sanitize-history.tsv");
    defer history.deinit();

    _ = try history.increment("adb shell demo", 100);
    _ = try history.increment("[200~adb shell demo~", 250);
    _ = try history.increment("[200~codex --yolo~", 180);
    _ = try history.increment("[200~ ~", 300);

    try sanitizeHistoryTable(alloc, &history);

    try std.testing.expectEqual(@as(usize, 2), history.map.count());
    const merged = history.get("adb shell demo");
    try std.testing.expectEqual(@as(u32, 2), merged.count);
    try std.testing.expectEqual(@as(i64, 250), merged.last_used);
    try std.testing.expectEqual(@as(u32, 1), history.get("codex --yolo").count);
    try std.testing.expectEqual(@as(u32, 0), history.get("[200~adb shell demo~").count);

    var c: Commands = .{
        .alloc = alloc,
        .catalog = try testDupeStrings(alloc, &.{}),
        .history = Ranking.Table.initNamed(alloc, "test-record-norm.tsv"),
        .seed = try alloc.alloc(SeedEntry, 0),
    };
    defer c.deinit();

    try std.testing.expect(try c.recordInMemory("[200~scrcpy -m 720~"));
    try std.testing.expectEqual(@as(u32, 1), c.history.get("scrcpy -m 720").count);
    try std.testing.expectEqual(@as(u32, 0), c.history.get("[200~scrcpy -m 720~").count);
    try std.testing.expect(!try c.recordInMemory("[200~ ~"));
}
