//! Unix-domain socket transport for the local Agent Control CLI (`adeck +ctl`).
//!
//! Wire protocol (one newline-delimited JSON object per request/response):
//!   Request:  {"name":"<capability>","params":{...}}
//!   Response: {"ok":true,"result":<capability JSON>}
//!         or: {"ok":false,"error":"<message>"}

const Server = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const agentipc = @import("../agentipc.zig");
const global = @import("../global.zig");
const Registry = @import("../capability/Registry.zig");

const log = std.log.scoped(.agent_ipc);
const max_message_size = 64 * 1024;

pub const AgentResult = struct {
    result: ?[]const u8 = null,
    err: ?[]const u8 = null,
};

pub const AgentDispatchFn = *const fn (
    ctx: ?*anyopaque,
    arena: Allocator,
    name: []const u8,
    params: []const u8,
) AgentResult;

pub const AgentApproveFn = *const fn (
    ctx: ?*anyopaque,
    capability: [:0]const u8,
    detail: [:0]const u8,
) bool;

pub const Options = struct {
    agent_ctx: ?*anyopaque = null,
    agent_dispatch_fn: AgentDispatchFn,
    agent_approve_fn: AgentApproveFn,
};

alloc: Allocator,
path: []const u8,
agent_ctx: ?*anyopaque,
agent_dispatch_fn: AgentDispatchFn,
agent_approve_fn: AgentApproveFn,
thread: ?std.Thread = null,
listener: ?std.Io.net.Server = null,
running: std.atomic.Value(bool) = .init(false),
active: std.atomic.Value(usize) = .init(0),

pub fn create(alloc: Allocator, opts: Options) !*Server {
    const self = try alloc.create(Server);
    errdefer alloc.destroy(self);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = agentipc.socketPath(&path_buf) orelse return error.NoSocketPath;
    const owned_path = try alloc.dupe(u8, path);
    errdefer alloc.free(owned_path);

    const address = try std.Io.net.UnixAddress.init(owned_path);
    if (address.connect(global.io())) |existing| {
        existing.close(global.io());
        return error.AddressInUse;
    } else |err| switch (err) {
        error.FileNotFound, error.ConnectionRefused => {},
        else => return err,
    }
    std.Io.Dir.deleteFileAbsolute(global.io(), owned_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    var listener = try address.listen(global.io(), .{});
    errdefer listener.deinit(global.io());
    std.Io.Dir.cwd().setFilePermissions(
        global.io(),
        owned_path,
        std.Io.File.Permissions.fromMode(0o600),
        .{},
    ) catch |err| {
        log.warn("unable to restrict Agent IPC socket permissions err={}", .{err});
    };

    self.* = .{
        .alloc = alloc,
        .path = owned_path,
        .agent_ctx = opts.agent_ctx,
        .agent_dispatch_fn = opts.agent_dispatch_fn,
        .agent_approve_fn = opts.agent_approve_fn,
        .listener = listener,
        .running = .init(true),
    };
    self.thread = try std.Thread.spawn(.{}, run, .{self});
    log.info("Agent Control IPC listening at {s}", .{owned_path});
    return self;
}

pub fn destroy(self: *Server) void {
    self.running.store(false, .seq_cst);
    if (self.listener) |listener| listener.socket.close(global.io());
    if (self.thread) |thread| thread.join();
    self.thread = null;
    self.listener = null;
    while (self.active.load(.seq_cst) > 0) {
        std.Io.sleep(global.io(), .fromMilliseconds(5), .awake) catch {};
    }
    std.Io.Dir.deleteFileAbsolute(global.io(), self.path) catch {};
    self.alloc.free(self.path);
    self.alloc.destroy(self);
}

fn run(self: *Server) void {
    while (self.running.load(.seq_cst)) {
        const connection = self.listener.?.accept(global.io()) catch |err| {
            if (!self.running.load(.seq_cst)) break;
            log.warn("Agent IPC accept failed err={}", .{err});
            continue;
        };
        _ = self.active.fetchAdd(1, .seq_cst);
        const thread = std.Thread.spawn(.{}, connectionThread, .{ self, connection }) catch |err| {
            _ = self.active.fetchSub(1, .seq_cst);
            connection.close(global.io());
            log.warn("Agent IPC connection thread failed err={}", .{err});
            continue;
        };
        thread.detach();
    }
}

fn connectionThread(self: *Server, stream: std.Io.net.Stream) void {
    defer _ = self.active.fetchSub(1, .seq_cst);
    defer stream.close(global.io());

    var read_buf: [max_message_size]u8 = undefined;
    var reader = stream.reader(global.io(), &read_buf);
    const line = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
        error.StreamTooLong => {
            log.warn("Agent IPC request exceeded {d} bytes", .{max_message_size});
            return;
        },
        else => return,
    };
    const body = std.mem.trim(u8, line, " \t\r\n");
    if (body.len == 0) return;

    var arena_state = std.heap.ArenaAllocator.init(self.alloc);
    defer arena_state.deinit();
    const response = self.handle(arena_state.allocator(), body) catch |err| {
        log.warn("Agent IPC request failed err={}", .{err});
        return;
    };
    var writer = stream.writer(global.io(), &.{});
    writer.interface.writeAll(response) catch return;
    writer.interface.writeByte('\n') catch return;
    writer.interface.flush() catch return;
}

pub fn handle(self: *Server, arena: Allocator, body: []const u8) ![]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, arena, body, .{}) catch
        return buildError(arena, "invalid JSON request");
    if (parsed.value != .object) return buildError(arena, "request must be a JSON object");

    const obj = parsed.value.object;
    const name = switch (obj.get("name") orelse return buildError(arena, "missing capability name")) {
        .string => |s| s,
        else => return buildError(arena, "capability name must be a string"),
    };
    const params_json: []const u8 = if (obj.get("params")) |params|
        try std.json.Stringify.valueAlloc(arena, params, .{})
    else
        "{}";

    if (Registry.find(name) == null) {
        return buildError(arena, "unknown capability");
    }
    if (Registry.risk(name) != .safe) {
        const capability = try arena.dupeSentinel(u8, name, 0);
        const detail = try approvalDetail(arena, name, params_json);
        if (!self.agent_approve_fn(self.agent_ctx, capability, detail)) {
            return buildError(arena, "The user denied this request.");
        }
    }
    const result = self.agent_dispatch_fn(
        self.agent_ctx,
        arena,
        name,
        params_json,
    );
    if (result.err) |err_msg| {
        return buildError(arena, err_msg);
    }
    return buildSuccess(arena, result.result orelse "{}");
}

fn buildSuccess(arena: Allocator, result_json: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"ok\":true,\"result\":");
    try w.writeAll(result_json);
    try w.writeByte('}');
    return out.written();
}

fn buildError(arena: Allocator, message: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"ok\":false,\"error\":");
    try writeJsonString(w, message);
    try w.writeByte('}');
    return out.written();
}

fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            else => if (c < 0x20)
                try w.print("\\u{x:0>4}", .{c})
            else
                try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

fn approvalDetail(arena: Allocator, name: []const u8, params_json: []const u8) ![:0]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, arena, params_json, .{}) catch
        return arena.dupeSentinel(u8, params_json, 0);
    defer parsed.deinit();
    if (parsed.value == .object) {
        const object = parsed.value.object;
        if (std.mem.eql(u8, name, "run_command")) {
            if (object.get("command")) |command| {
                if (command == .string) return arena.dupeSentinel(u8, command.string, 0);
            }
        }
        if (object.get("surface_id")) |surface| {
            if (surface == .string) return arena.dupeSentinel(u8, surface.string, 0);
        }
    }
    return arena.dupeSentinel(u8, params_json, 0);
}

test "handle dispatches safe capability and gates risky capability" {
    const testing = std.testing;
    const Context = struct {
        approve_called: bool = false,
        approve_result: bool = true,
        last_name: []const u8 = "",
        last_params: []const u8 = "",
    };

    const dispatch = struct {
        fn call(ctx_raw: ?*anyopaque, arena: Allocator, name: []const u8, params: []const u8) AgentResult {
            const ctx: *Context = @ptrCast(@alignCast(ctx_raw.?));
            ctx.last_name = arena.dupe(u8, name) catch name;
            ctx.last_params = arena.dupe(u8, params) catch params;
            return .{ .result = "{\"terminals\":[]}" };
        }
    }.call;

    const approve = struct {
        fn call(ctx_raw: ?*anyopaque, _: [:0]const u8, _: [:0]const u8) bool {
            const ctx: *Context = @ptrCast(@alignCast(ctx_raw.?));
            ctx.approve_called = true;
            return ctx.approve_result;
        }
    }.call;

    var ctx: Context = .{};
    var server: Server = .{
        .alloc = testing.allocator,
        .path = "",
        .agent_ctx = &ctx,
        .agent_dispatch_fn = dispatch,
        .agent_approve_fn = approve,
    };

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Safe capability runs without approval.
    const ok_resp = try server.handle(arena, "{\"name\":\"list_terminals\",\"params\":{}}");
    try testing.expectEqualStrings("{\"ok\":true,\"result\":{\"terminals\":[]}}", ok_resp);
    try testing.expect(!ctx.approve_called);
    try testing.expectEqualStrings("list_terminals", ctx.last_name);

    // Risky capability denied by user returns error without dispatching.
    ctx.approve_result = false;
    const denied_resp = try server.handle(arena, "{\"name\":\"run_command\",\"params\":{\"surface_id\":\"1\",\"command\":\"rm -rf\"}}");
    try testing.expectEqualStrings("{\"ok\":false,\"error\":\"The user denied this request.\"}", denied_resp);
    try testing.expect(ctx.approve_called);
    try testing.expectEqualStrings("list_terminals", ctx.last_name);

    // Unknown capability rejected.
    const unknown_resp = try server.handle(arena, "{\"name\":\"nonexistent\",\"params\":{}}");
    try testing.expectEqualStrings("{\"ok\":false,\"error\":\"unknown capability\"}", unknown_resp);
}
