//! Clipboard history backing store.
//!
//! Backend: system libsqlite3 (`libsqlite3.tbd` on macOS; Xcode links `-lsqlite3`).
//! Uses WAL mode, `synchronous = NORMAL`, `auto_vacuum = INCREMENTAL`, and an
//! FTS5 trigram index (with LIKE fallback for short queries or non-FTS5 builds).
//!
//! Deduplication: before insert, SELECT by xxHash3 hash and update copy_count +
//! last_copied_at on hit.
//! Eviction: separate pools for text/file and image, each keeping the newest N
//! rows by last_copied_at and incrementally reclaiming freed pages.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Config = @import("Config.zig");
const Xxh3 = @import("Xxh3.zig");
const global = @import("../global.zig");

// 手写 sqlite3 C 声明（避免依赖具体 SDK 头文件；符号靠 -lsqlite3 提供）。
pub const c = struct {
    pub const sqlite3 = opaque {};
    pub const sqlite3_stmt = opaque {};
    pub const SQLITE_OK: c_int = 0;
    pub const SQLITE_ROW: c_int = 100;
    pub const SQLITE_DONE: c_int = 101;

    /// SQLite `SQLITE_STATIC` = null destructor: 调用方保证 buffer 在 stmt 使用期间存活。
    /// 本模块所有 bind 调用都在 stmt 生命周期内持有原 slice，直接用 null 更省心。
    pub const SQLITE_STATIC: Destructor = null;

    pub const Destructor = ?*const fn (?*anyopaque) callconv(.c) void;

    pub extern "sqlite3" fn sqlite3_open(filename: [*:0]const u8, ppDb: **sqlite3) c_int;
    pub extern "sqlite3" fn sqlite3_close(db: *sqlite3) c_int;
    pub extern "sqlite3" fn sqlite3_exec(
        db: *sqlite3,
        sql: [*:0]const u8,
        cb: ?*anyopaque,
        arg: ?*anyopaque,
        errmsg: ?*?[*:0]u8,
    ) c_int;
    pub extern "sqlite3" fn sqlite3_prepare_v2(
        db: *sqlite3,
        sql: [*]const u8,
        nBytes: c_int,
        ppStmt: **sqlite3_stmt,
        pzTail: ?*[*:0]const u8,
    ) c_int;
    pub extern "sqlite3" fn sqlite3_step(stmt: *sqlite3_stmt) c_int;
    pub extern "sqlite3" fn sqlite3_finalize(stmt: *sqlite3_stmt) c_int;
    pub extern "sqlite3" fn sqlite3_reset(stmt: *sqlite3_stmt) c_int;
    pub extern "sqlite3" fn sqlite3_bind_text(
        stmt: *sqlite3_stmt,
        idx: c_int,
        text: [*]const u8,
        n: c_int,
        destructor: Destructor,
    ) c_int;
    pub extern "sqlite3" fn sqlite3_bind_null(stmt: *sqlite3_stmt, idx: c_int) c_int;
    pub extern "sqlite3" fn sqlite3_bind_int(stmt: *sqlite3_stmt, idx: c_int, v: c_int) c_int;
    pub extern "sqlite3" fn sqlite3_bind_int64(stmt: *sqlite3_stmt, idx: c_int, v: i64) c_int;
    pub extern "sqlite3" fn sqlite3_column_int64(stmt: *sqlite3_stmt, col: c_int) i64;
    pub extern "sqlite3" fn sqlite3_column_int(stmt: *sqlite3_stmt, col: c_int) c_int;
    pub extern "sqlite3" fn sqlite3_column_text(stmt: *sqlite3_stmt, col: c_int) ?[*:0]const u8;
    pub extern "sqlite3" fn sqlite3_last_insert_rowid(db: *sqlite3) i64;
    pub extern "sqlite3" fn sqlite3_errmsg(db: *sqlite3) [*:0]const u8;
    pub extern "sqlite3" fn sqlite3_free(ptr: ?*anyopaque) void;
};

/// SQLITE_TRANSIENT 在 Zig 里因为 `-1` 无法作为对齐指针字面量而不好表达；
/// 本模块所有 bind 调用点都能保证入参 slice 至少存活到 sqlite3_step 完成，
/// 因此直接传 `SQLITE_STATIC`（null）即可，sqlite 不会尝试拷贝也不会释放。
inline fn sqliteTransient() c.Destructor {
    return c.SQLITE_STATIC;
}

pub const ContentType = enum {
    text,
    image,
    file,

    pub fn asStr(self: ContentType) [:0]const u8 {
        return switch (self) {
            .text => "text",
            .image => "image",
            .file => "file",
        };
    }

    pub fn fromStr(s: []const u8) ?ContentType {
        if (std.mem.eql(u8, s, "text")) return .text;
        if (std.mem.eql(u8, s, "image")) return .image;
        if (std.mem.eql(u8, s, "file")) return .file;
        return null;
    }
};

pub const Item = struct {
    id: i64,
    content_type: ContentType,
    text: ?[]u8 = null,
    file_path: ?[]u8 = null,
    image_filename: ?[]u8 = null,
    hash: u64,
    source_app: ?[]u8 = null,
    last_copied_at: i64,
    copy_count: u32 = 1,

    pub fn deinit(self: *Item, alloc: Allocator) void {
        if (self.text) |v| alloc.free(v);
        if (self.file_path) |v| alloc.free(v);
        if (self.image_filename) |v| alloc.free(v);
        if (self.source_app) |v| alloc.free(v);
    }
};

fn initItem(
    id: i64,
    content_type: ContentType,
    text_content: ?[]u8,
    image_filename: ?[]u8,
    hash: u64,
    source_app: ?[]u8,
    last_copied_at: i64,
    copy_count: u32,
) Item {
    return .{
        .id = id,
        .content_type = content_type,
        .text = if (content_type == .text) text_content else null,
        .file_path = if (content_type == .file) text_content else null,
        .image_filename = image_filename,
        .hash = hash,
        .source_app = source_app,
        .last_copied_at = last_copied_at,
        .copy_count = copy_count,
    };
}

pub const Limits = struct {
    max_text: u64 = 500,
    max_image: u64 = 100,
};

pub const Store = struct {
    alloc: Allocator,
    db: *c.sqlite3,
    limits: Limits,
    image_dir: []u8, // owned
    has_fts: bool = false,

    pub fn open(alloc: Allocator, limits: Limits) !Store {
        const root = try Config.rootDir(alloc);
        defer alloc.free(root);
        return openAt(alloc, root, limits);
    }

    pub fn openAt(alloc: Allocator, root: []const u8, limits: Limits) !Store {
        // Ensure root directory exists.
        std.Io.Dir.createDirAbsolute(global.io(), root, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        // Ensure image attachment directory exists.
        const image_dir = try std.fs.path.join(alloc, &.{ root, "clipboard" });
        errdefer alloc.free(image_dir);
        std.Io.Dir.createDirAbsolute(global.io(), image_dir, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };

        const db_path = try std.fs.path.joinZ(alloc, &.{ root, "clipboard.db" });
        defer alloc.free(db_path);

        var raw: *c.sqlite3 = undefined;
        if (c.sqlite3_open(db_path.ptr, &raw) != c.SQLITE_OK) {
            return error.SqliteOpenFailed;
        }
        errdefer _ = c.sqlite3_close(raw);

        // Configure durability, concurrency, and incremental page reclamation.
        // Changing auto_vacuum on an existing database requires a one-time VACUUM,
        // which also reclaims any accumulated dead freelist pages immediately.
        _ = c.sqlite3_exec(raw, "PRAGMA busy_timeout = 1000;", null, null, null);
        if (querySingleInt(raw, "PRAGMA auto_vacuum;") != 2) {
            _ = c.sqlite3_exec(raw, "PRAGMA auto_vacuum = INCREMENTAL;", null, null, null);
            _ = c.sqlite3_exec(raw, "VACUUM;", null, null, null);
        }
        _ = c.sqlite3_exec(raw, "PRAGMA journal_mode = WAL;", null, null, null);
        _ = c.sqlite3_exec(raw, "PRAGMA synchronous = NORMAL;", null, null, null);
        _ = c.sqlite3_exec(raw, "PRAGMA temp_store = MEMORY;", null, null, null);

        // Primary table and indexes.
        try execOrError(raw,
            \\CREATE TABLE IF NOT EXISTS clipboard_items (
            \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\    content_type TEXT NOT NULL,
            \\    text_content TEXT,
            \\    image_path TEXT,
            \\    hash INTEGER NOT NULL,
            \\    source_app TEXT,
            \\    last_copied_at INTEGER NOT NULL,
            \\    copy_count INTEGER DEFAULT 1,
            \\    pinned INTEGER DEFAULT 0
            \\);
        );
        try execOrError(raw, "CREATE INDEX IF NOT EXISTS idx_hash ON clipboard_items(hash);");
        try execOrError(raw, "CREATE INDEX IF NOT EXISTS idx_last_copied ON clipboard_items(last_copied_at DESC);");

        const has_fts = setupFts5(raw);

        return .{
            .alloc = alloc,
            .db = raw,
            .limits = limits,
            .image_dir = image_dir,
            .has_fts = has_fts,
        };
    }

    pub fn close(self: *Store) void {
        _ = c.sqlite3_close(self.db);
        self.alloc.free(self.image_dir);
    }

    pub fn setLimits(self: *Store, limits: Limits) !void {
        self.limits = limits;
        try self.evict();
    }

    /// 插入一条文本；返回 rowid（若命中去重则返回已有行的 rowid）。
    pub fn insertText(self: *Store, text: []const u8, source_app: ?[]const u8) !i64 {
        const h = Xxh3.hash(text);
        if (try self.findByHash(h)) |id| {
            try self.touch(id);
            return id;
        }
        const now = std.Io.Timestamp.now(global.io(), .real).toSeconds();
        const id = try self.insertRow(.text, .{
            .text = text,
            .file_path = null,
            .image_filename = null,
            .hash = h,
            .source_app = source_app,
            .now = now,
        });
        try self.evict();
        return id;
    }

    pub fn insertFile(self: *Store, path: []const u8, source_app: ?[]const u8) !i64 {
        const h = Xxh3.hash(path);
        if (try self.findByHash(h)) |id| {
            try self.touch(id);
            return id;
        }
        const now = std.Io.Timestamp.now(global.io(), .real).toSeconds();
        const id = try self.insertRow(.file, .{
            .text = path, // file 类型也用 text_content 存 path
            .file_path = path,
            .image_filename = null,
            .hash = h,
            .source_app = source_app,
            .now = now,
        });
        try self.evict();
        return id;
    }

    /// 插入一张图片（PNG 字节）。图片文件写到 `<image_dir>/<hash>.png`，DB 只记文件名。
    pub fn insertImage(
        self: *Store,
        png: []const u8,
        source_app: ?[]const u8,
    ) !i64 {
        const h = Xxh3.hash(png);
        if (try self.findByHash(h)) |id| {
            try self.touch(id);
            return id;
        }
        // 写文件。
        var name_buf: [40]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "{x}.png", .{h});
        const full = try std.fs.path.join(self.alloc, &.{ self.image_dir, name });
        defer self.alloc.free(full);
        {
            const f = try std.Io.Dir.createFileAbsolute(global.io(), full, .{ .truncate = true });
            defer f.close(global.io());
            try f.writeStreamingAll(global.io(), png);
        }
        const now = std.Io.Timestamp.now(global.io(), .real).toSeconds();
        const id = try self.insertRow(.image, .{
            .text = null,
            .file_path = null,
            .image_filename = name,
            .hash = h,
            .source_app = source_app,
            .now = now,
        });
        try self.evict();
        return id;
    }

    pub fn delete(self: *Store, id: i64) !void {
        // Remove the associated PNG image file first when present.
        var stmt: *c.sqlite3_stmt = undefined;
        const sql = "SELECT image_path FROM clipboard_items WHERE id = ?";
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.SQLITE_OK) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, id);
        if (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            if (c.sqlite3_column_text(stmt, 0)) |img| {
                const name = std.mem.span(img);
                const full = try std.fs.path.join(self.alloc, &.{ self.image_dir, name });
                defer self.alloc.free(full);
                std.Io.Dir.deleteFileAbsolute(global.io(), full) catch {};
            }
        }
        try execFmt(self.db, "DELETE FROM clipboard_items WHERE id = {d}", .{id}, self.alloc);
        _ = c.sqlite3_exec(self.db, "PRAGMA incremental_vacuum(64);", null, null, null);
    }

    pub fn clear(self: *Store) !void {
        // Delete all stored PNG image files.
        var dir = std.Io.Dir.openDirAbsolute(global.io(), self.image_dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer dir.close(global.io());
        var it = dir.iterate();
        while (try it.next(global.io())) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".png")) {
                dir.deleteFile(global.io(), entry.name) catch {};
            }
        }
        try execOrError(self.db, "DELETE FROM clipboard_items");
        _ = c.sqlite3_exec(self.db, "PRAGMA incremental_vacuum;", null, null, null);
    }

    pub fn imageDir(self: *const Store) []const u8 {
        return self.image_dir;
    }

    /// Read the most recent items with pagination. Caller owns the returned slice and item buffers.
    pub fn recent(self: *Store, limit: u64, offset: u64) ![]Item {
        return self.exec2i64(
            "SELECT id, content_type, text_content, image_path, hash, source_app, last_copied_at, copy_count " ++
                "FROM clipboard_items ORDER BY last_copied_at DESC, id DESC LIMIT ? OFFSET ?",
            .{ @as(i64, @intCast(limit)), @as(i64, @intCast(offset)) },
        );
    }

    /// Search text_content using the FTS5 trigram index when query length >= 3
    /// codepoints, falling back to LIKE for shorter queries or non-FTS5 builds.
    pub fn search(self: *Store, query_text: []const u8, limit: u64, offset: u64) ![]Item {
        if (self.has_fts and canUseFtsTrigram(query_text)) {
            if (self.searchFts5(query_text, limit, offset)) |items| {
                return items;
            } else |_| {
                // Fall back to LIKE if FTS5 query parsing rejects unusual input.
            }
        }

        const escaped = try escapeLikePattern(self.alloc, query_text);
        defer self.alloc.free(escaped);
        const pattern = try std.fmt.allocPrint(self.alloc, "%{s}%", .{escaped});
        defer self.alloc.free(pattern);

        var stmt: *c.sqlite3_stmt = undefined;
        const sql =
            "SELECT id, content_type, text_content, image_path, hash, source_app, last_copied_at, copy_count " ++
            "FROM clipboard_items WHERE text_content LIKE ? ESCAPE '\\' OR source_app LIKE ? ESCAPE '\\' " ++
            "ORDER BY last_copied_at DESC, id DESC LIMIT ? OFFSET ?";
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.SQLITE_OK) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_text(stmt, 1, pattern.ptr, @intCast(pattern.len), sqliteTransient());
        _ = c.sqlite3_bind_text(stmt, 2, pattern.ptr, @intCast(pattern.len), sqliteTransient());
        _ = c.sqlite3_bind_int64(stmt, 3, @intCast(limit));
        _ = c.sqlite3_bind_int64(stmt, 4, @intCast(offset));
        return self.collect(stmt);
    }

    fn escapeLikePattern(alloc: Allocator, raw: []const u8) ![]u8 {
        var out = try std.ArrayList(u8).initCapacity(alloc, raw.len);
        errdefer out.deinit(alloc);
        for (raw) |ch| {
            if (ch == '\\' or ch == '%' or ch == '_') {
                try out.append(alloc, '\\');
            }
            try out.append(alloc, ch);
        }
        return try out.toOwnedSlice(alloc);
    }

    fn searchFts5(self: *Store, query_text: []const u8, limit: u64, offset: u64) ![]Item {
        const phrase = try formatFts5Phrase(self.alloc, query_text);
        defer self.alloc.free(phrase);

        var stmt: *c.sqlite3_stmt = undefined;
        const sql =
            "SELECT ci.id, ci.content_type, ci.text_content, ci.image_path, ci.hash, ci.source_app, ci.last_copied_at, ci.copy_count " ++
            "FROM clipboard_items ci " ++
            "JOIN clipboard_items_fts fts ON fts.rowid = ci.id " ++
            "WHERE clipboard_items_fts MATCH ? " ++
            "ORDER BY ci.last_copied_at DESC, ci.id DESC LIMIT ? OFFSET ?";
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.SQLITE_OK) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_text(stmt, 1, phrase.ptr, @intCast(phrase.len), sqliteTransient());
        _ = c.sqlite3_bind_int64(stmt, 2, @intCast(limit));
        _ = c.sqlite3_bind_int64(stmt, 3, @intCast(offset));
        return self.collect(stmt);
    }

    // ---- internal ----

    fn findByHash(self: *Store, h: u64) !?i64 {
        var stmt: *c.sqlite3_stmt = undefined;
        const sql = "SELECT id FROM clipboard_items WHERE hash = ? LIMIT 1";
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.SQLITE_OK) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, @bitCast(h));
        return switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => c.sqlite3_column_int64(stmt, 0),
            c.SQLITE_DONE => null,
            else => error.SqliteStepFailed,
        };
    }

    fn touch(self: *Store, id: i64) !void {
        try execFmt(
            self.db,
            "UPDATE clipboard_items SET copy_count = copy_count + 1, last_copied_at = {d} WHERE id = {d}",
            .{ std.Io.Timestamp.now(global.io(), .real).toSeconds(), id },
            self.alloc,
        );
    }

    const InsertRow = struct {
        text: ?[]const u8,
        file_path: ?[]const u8,
        image_filename: ?[]const u8,
        hash: u64,
        source_app: ?[]const u8,
        now: i64,
    };

    fn insertRow(self: *Store, ct: ContentType, r: InsertRow) !i64 {
        var stmt: *c.sqlite3_stmt = undefined;
        const sql =
            "INSERT INTO clipboard_items(content_type, text_content, image_path, hash, source_app, last_copied_at, copy_count) " ++
            "VALUES(?, ?, ?, ?, ?, ?, 1)";
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.SQLITE_OK) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt);

        const ct_str = ct.asStr();
        _ = c.sqlite3_bind_text(stmt, 1, ct_str.ptr, @intCast(ct_str.len), sqliteTransient());
        try bindTextOrNull(stmt, 2, r.text);
        try bindTextOrNull(stmt, 3, r.image_filename);
        _ = c.sqlite3_bind_int64(stmt, 4, @bitCast(r.hash));
        try bindTextOrNull(stmt, 5, r.source_app);
        _ = c.sqlite3_bind_int64(stmt, 6, r.now);

        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
        _ = r.file_path; // 保留字段但没用到（file 类型用 text_content 存路径）。
        return c.sqlite3_last_insert_rowid(self.db);
    }

    fn evict(self: *Store) !void {
        // Two independent pools, each evicting oldest items past its limit.
        const deleted_text = try self.evictOne("text", "content_type IN ('text','file')", self.limits.max_text);
        const deleted_image = try self.evictOne("image", "content_type = 'image'", self.limits.max_image);
        if (deleted_text + deleted_image > 0) {
            _ = c.sqlite3_exec(self.db, "PRAGMA incremental_vacuum(64);", null, null, null);
        }
    }

    fn evictOne(self: *Store, tag: []const u8, where: []const u8, max_count: u64) !usize {
        _ = tag;
        // Collect expired IDs and image filenames first, then delete in one transaction.
        var stmt: *c.sqlite3_stmt = undefined;
        const sql_a = "SELECT id, image_path FROM clipboard_items WHERE ";
        const sql_b = " ORDER BY last_copied_at DESC LIMIT -1 OFFSET ";
        const combined = try std.fmt.allocPrint(self.alloc, "{s}{s}{s}{d}", .{ sql_a, where, sql_b, max_count });
        defer self.alloc.free(combined);

        if (c.sqlite3_prepare_v2(self.db, combined.ptr, @intCast(combined.len), &stmt, null) != c.SQLITE_OK) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt);

        var to_delete: std.ArrayList(i64) = .empty;
        defer to_delete.deinit(self.alloc);

        while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            const id = c.sqlite3_column_int64(stmt, 0);
            try to_delete.append(self.alloc, id);
            if (c.sqlite3_column_text(stmt, 1)) |img| {
                const name = std.mem.span(img);
                const full = try std.fs.path.join(self.alloc, &.{ self.image_dir, name });
                defer self.alloc.free(full);
                std.Io.Dir.deleteFileAbsolute(global.io(), full) catch {};
            }
        }
        if (to_delete.items.len == 0) return 0;

        const use_tx = to_delete.items.len > 1;
        if (use_tx) try execOrError(self.db, "BEGIN IMMEDIATE;");
        errdefer if (use_tx) {
            _ = c.sqlite3_exec(self.db, "ROLLBACK;", null, null, null);
        };
        for (to_delete.items) |id| {
            try execFmt(self.db, "DELETE FROM clipboard_items WHERE id = {d}", .{id}, self.alloc);
        }
        if (use_tx) try execOrError(self.db, "COMMIT;");
        return to_delete.items.len;
    }

    /// Materialize all rows from a prepared statement into owned items.
    fn collect(self: *Store, stmt: *c.sqlite3_stmt) ![]Item {
        var out: std.ArrayList(Item) = .empty;
        errdefer {
            for (out.items) |*it| it.deinit(self.alloc);
            out.deinit(self.alloc);
        }
        while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            const id = c.sqlite3_column_int64(stmt, 0);
            const ct_raw = c.sqlite3_column_text(stmt, 1) orelse continue;
            const ct = ContentType.fromStr(std.mem.span(ct_raw)) orelse continue;
            const text_content = if (ct == .image) null else try dupeCol(self.alloc, stmt, 2);
            errdefer if (text_content) |value| self.alloc.free(value);
            const img = try dupeCol(self.alloc, stmt, 3);
            errdefer if (img) |value| self.alloc.free(value);
            const hash_i64 = c.sqlite3_column_int64(stmt, 4);
            const src = try dupeCol(self.alloc, stmt, 5);
            errdefer if (src) |value| self.alloc.free(value);
            const last = c.sqlite3_column_int64(stmt, 6);
            const cnt: u32 = @intCast(c.sqlite3_column_int(stmt, 7));

            try out.append(self.alloc, initItem(
                id,
                ct,
                text_content,
                img,
                @bitCast(hash_i64),
                src,
                last,
                cnt,
            ));
        }
        return try out.toOwnedSlice(self.alloc);
    }

    fn exec2i64(self: *Store, sql: []const u8, params: anytype) ![]Item {
        var stmt: *c.sqlite3_stmt = undefined;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.SQLITE_OK) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt);
        inline for (params, 0..) |p, i| {
            _ = c.sqlite3_bind_int64(stmt, @intCast(i + 1), p);
        }
        return self.collect(stmt);
    }
};

fn bindTextOrNull(stmt: *c.sqlite3_stmt, idx: c_int, s: ?[]const u8) !void {
    if (s) |v| {
        _ = c.sqlite3_bind_text(stmt, idx, v.ptr, @intCast(v.len), sqliteTransient());
    } else {
        _ = c.sqlite3_bind_null(stmt, idx);
    }
}

fn dupeCol(alloc: Allocator, stmt: *c.sqlite3_stmt, col: c_int) !?[]u8 {
    const raw = c.sqlite3_column_text(stmt, col) orelse return null;
    const s = std.mem.span(raw);
    return try alloc.dupe(u8, s);
}

fn execOrError(db: *c.sqlite3, sql: [:0]const u8) !void {
    if (c.sqlite3_exec(db, sql.ptr, null, null, null) != c.SQLITE_OK) {
        return error.SqliteExecFailed;
    }
}

fn execFmt(db: *c.sqlite3, comptime fmt: []const u8, args: anytype, alloc: Allocator) !void {
    const sql = try std.fmt.allocPrintSentinel(alloc, fmt, args, 0);
    defer alloc.free(sql);
    try execOrError(db, sql);
}

fn querySingleInt(db: *c.sqlite3, sql: [:0]const u8) i64 {
    var stmt: *c.sqlite3_stmt = undefined;
    if (c.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt, null) != c.SQLITE_OK) {
        return 0;
    }
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
        return c.sqlite3_column_int64(stmt, 0);
    }
    return 0;
}

/// Initializes an external-content FTS5 trigram index synced via triggers.
/// Returns false when FTS5 is unavailable so callers can gracefully fall back to LIKE.
fn setupFts5(db: *c.sqlite3) bool {
    const create_fts =
        \\CREATE VIRTUAL TABLE IF NOT EXISTS clipboard_items_fts
        \\USING fts5(text_content, content='clipboard_items', content_rowid='id', tokenize='trigram');
    ;
    if (c.sqlite3_exec(db, create_fts, null, null, null) != c.SQLITE_OK) {
        return false;
    }

    const triggers =
        \\CREATE TRIGGER IF NOT EXISTS clipboard_items_ai AFTER INSERT ON clipboard_items
        \\WHEN new.text_content IS NOT NULL BEGIN
        \\    INSERT INTO clipboard_items_fts(rowid, text_content) VALUES (new.id, new.text_content);
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS clipboard_items_ad AFTER DELETE ON clipboard_items
        \\WHEN old.text_content IS NOT NULL BEGIN
        \\    INSERT INTO clipboard_items_fts(clipboard_items_fts, rowid, text_content)
        \\    VALUES('delete', old.id, old.text_content);
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS clipboard_items_au AFTER UPDATE OF text_content ON clipboard_items BEGIN
        \\    INSERT INTO clipboard_items_fts(clipboard_items_fts, rowid, text_content)
        \\    SELECT 'delete', old.id, old.text_content WHERE old.text_content IS NOT NULL;
        \\    INSERT INTO clipboard_items_fts(rowid, text_content)
        \\    SELECT new.id, new.text_content WHERE new.text_content IS NOT NULL;
        \\END;
    ;
    if (c.sqlite3_exec(db, triggers, null, null, null) != c.SQLITE_OK) {
        return false;
    }

    if (querySingleInt(db, "PRAGMA user_version;") < 1) {
        if (c.sqlite3_exec(
            db,
            "INSERT INTO clipboard_items_fts(clipboard_items_fts) VALUES('rebuild'); PRAGMA user_version = 1;",
            null,
            null,
            null,
        ) != c.SQLITE_OK) {
            return false;
        }
    }
    return true;
}

fn canUseFtsTrigram(query_text: []const u8) bool {
    if (std.mem.indexOfScalar(u8, query_text, 0) != null) return false;
    const count = std.unicode.utf8CountCodepoints(query_text) catch return false;
    return count >= 3;
}

/// Wraps `query_text` in an FTS5 phrase literal, doubling embedded quotes.
fn formatFts5Phrase(alloc: Allocator, query_text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '"');
    for (query_text) |ch| {
        if (ch == '"') {
            try out.append(alloc, '"');
        }
        try out.append(alloc, ch);
    }
    try out.append(alloc, '"');
    return try out.toOwnedSlice(alloc);
}

test "file items own text content exactly once" {
    const alloc = std.testing.allocator;
    const path = try alloc.dupe(u8, "/tmp/example.txt");
    var item = initItem(1, .file, path, null, 2, null, 3, 1);
    defer item.deinit(alloc);

    try std.testing.expect(item.text == null);
    try std.testing.expectEqualStrings("/tmp/example.txt", item.file_path.?);
}

test "clipboard store configures WAL, incremental auto_vacuum, and FTS5 trigram search" {
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const root = try tmp_dir.dir.realPathFileAlloc(global.io(), ".", alloc);
    defer alloc.free(root);

    var store = try Store.openAt(alloc, root, .{ .max_text = 3, .max_image = 2 });
    defer store.close();

    try std.testing.expectEqual(@as(i64, 2), querySingleInt(store.db, "PRAGMA auto_vacuum;"));
    try std.testing.expect(store.has_fts);

    _ = try store.insertText("Android 礼物轨道层级排查", "Adeck");
    _ = try store.insertText("Fix \"quoted\" build issue", "Terminal");
    _ = try store.insertText("alpha beta gamma", "Notes");

    // CJK >= 3 codepoints via FTS5 trigram.
    {
        const hits = try store.search("礼物轨道", 10, 0);
        defer {
            for (hits) |*it| it.deinit(alloc);
            alloc.free(hits);
        }
        try std.testing.expectEqual(@as(usize, 1), hits.len);
        try std.testing.expectEqualStrings("Android 礼物轨道层级排查", hits[0].text.?);
    }

    // Embedded quotes + case-insensitive ASCII via FTS5 trigram.
    {
        const hits = try store.search("\"QUOTED\" BUILD", 10, 0);
        defer {
            for (hits) |*it| it.deinit(alloc);
            alloc.free(hits);
        }
        try std.testing.expectEqual(@as(usize, 1), hits.len);
        try std.testing.expectEqualStrings("Fix \"quoted\" build issue", hits[0].text.?);
    }

    // Short < 3 codepoint query falls back to LIKE.
    {
        const hits = try store.search("礼物", 10, 0);
        defer {
            for (hits) |*it| it.deinit(alloc);
            alloc.free(hits);
        }
        try std.testing.expectEqual(@as(usize, 1), hits.len);
    }

    // Eviction removes oldest rows and keeps FTS5 consistent.
    const id4 = try store.insertText("fourth entry triggers eviction", "Notes");
    try std.testing.expect(id4 > 0);
    {
        const recent_items = try store.recent(10, 0);
        defer {
            for (recent_items) |*it| it.deinit(alloc);
            alloc.free(recent_items);
        }
        try std.testing.expectEqual(@as(usize, 3), recent_items.len);
    }

    // Delete removes entry from FTS5 as well.
    try store.delete(id4);
    {
        const hits = try store.search("triggers eviction", 10, 0);
        defer {
            for (hits) |*it| it.deinit(alloc);
            alloc.free(hits);
        }
        try std.testing.expectEqual(@as(usize, 0), hits.len);
    }
}

test "clipboard store upgrades legacy DB to incremental auto_vacuum and rebuilds FTS5" {
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const root = try tmp_dir.dir.realPathFileAlloc(global.io(), ".", alloc);
    defer alloc.free(root);

    const db_path = try std.fs.path.joinZ(alloc, &.{ root, "clipboard.db" });
    defer alloc.free(db_path);

    // Seed a legacy DB with auto_vacuum = 0, delete journal mode, a pre-existing row,
    // and large deleted rows that leave dead freelist pages behind.
    {
        var raw: *c.sqlite3 = undefined;
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(db_path.ptr, &raw));
        defer _ = c.sqlite3_close(raw);

        try execOrError(raw, "PRAGMA auto_vacuum = NONE; PRAGMA journal_mode = DELETE;");
        try execOrError(raw,
            \\CREATE TABLE clipboard_items (
            \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\    content_type TEXT NOT NULL,
            \\    text_content TEXT,
            \\    image_path TEXT,
            \\    hash INTEGER NOT NULL,
            \\    source_app TEXT,
            \\    last_copied_at INTEGER NOT NULL,
            \\    copy_count INTEGER DEFAULT 1,
            \\    pinned INTEGER DEFAULT 0
            \\);
        );
        try execOrError(raw, "INSERT INTO clipboard_items(content_type, text_content, hash, last_copied_at) VALUES('text', 'legacy clipboard entry 历史数据', 12345, 1000);");
        // Insert and delete bloated rows to create dead freelist pages.
        for (0..40) |i| {
            try execFmt(
                raw,
                "INSERT INTO clipboard_items(content_type, text_content, hash, last_copied_at) VALUES('text', printf('%.*c', 8000, 'x'), {d}, 900);",
                .{@as(u64, 20000 + i)},
                alloc,
            );
        }
        try execOrError(raw, "DELETE FROM clipboard_items WHERE hash >= 20000;");
        try std.testing.expect(querySingleInt(raw, "PRAGMA freelist_count;") > 20);
        try std.testing.expectEqual(@as(i64, 0), querySingleInt(raw, "PRAGMA auto_vacuum;"));
    }

    // Reopening via Store.openAt should migrate auto_vacuum -> INCREMENTAL, reclaim
    // freelist pages via one-time VACUUM, and rebuild FTS5 for pre-existing rows.
    var store = try Store.openAt(alloc, root, .{ .max_text = 100, .max_image = 20 });
    defer store.close();

    try std.testing.expectEqual(@as(i64, 2), querySingleInt(store.db, "PRAGMA auto_vacuum;"));
    try std.testing.expectEqual(@as(i64, 0), querySingleInt(store.db, "PRAGMA freelist_count;"));
    try std.testing.expect(store.has_fts);

    const hits = try store.search("历史数据", 10, 0);
    defer {
        for (hits) |*it| it.deinit(alloc);
        alloc.free(hits);
    }
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings("legacy clipboard entry 历史数据", hits[0].text.?);
}
