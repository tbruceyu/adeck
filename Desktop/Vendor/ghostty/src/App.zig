//! App is the primary GUI application for ghostty. This builds the window,
//! sets up the renderer, etc. The primary run loop is started by calling
//! the "run" function.
const App = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const apprt = @import("apprt.zig");
const Surface = @import("Surface.zig");
const input = @import("input.zig");
const configpkg = @import("config.zig");
const Config = configpkg.Config;
const BlockingQueue = @import("datastruct/main.zig").BlockingQueue;
const renderer = @import("renderer.zig");
const font = @import("font/main.zig");
const agentipcpkg = @import("agentipc.zig");
const terminalpkg = @import("terminal/main.zig");
const capabilitypkg = @import("capability.zig");
const global = @import("global.zig");

const log = std.log.scoped(.app);

const SurfaceList = std.ArrayListUnmanaged(*apprt.Surface);

/// General purpose allocator
alloc: Allocator,

/// The list of surfaces that are currently active.
surfaces: SurfaceList,

/// This is true if the app that Ghostty is in is focused. This may
/// mean that no surfaces (terminals) are focused but the app is still
/// focused, i.e. may an about window. On macOS, this concept is known
/// as the "active" app while focused windows are known as the
/// "main" window.
///
/// This is used to determine if keyboard shortcuts that are non-global
/// should be processed. If the app is not focused, then we don't want
/// to process keyboard shortcuts that are not global.
///
/// This defaults to true since we assume that the app is focused when
/// Ghostty is initialized but a well behaved apprt should call
/// focusEvent to set this to the correct value right away.
focused: bool = true,

/// The last focused surface. This surface may not be valid;
/// you must always call hasSurface to validate it.
focused_surface: ?*Surface = null,

/// The mailbox that can be used to send this thread messages. Note
/// this is a blocking queue so if it is full you will get errors (or block).
mailbox: Mailbox.Queue,

/// The set of font GroupCache instances shared by surfaces with the
/// same font configuration.
font_grid_set: font.SharedGridSet,

/// The app-scoped render device, shared by the renderers of all surfaces.
device: ?*renderer.Device,

// Used to rate limit desktop notifications. Some platforms (notably macOS) will
// run out of resources if desktop notifications are sent too fast and the OS
// will kill Ghostty.
last_notification_time: ?std.Io.Timestamp = null,
last_notification_digest: u64 = 0,

/// The conditional state of the configuration. See the equivalent field
/// in the Surface struct for more information. In this case, this applies
/// to the app-level config and as a default for new surfaces.
config_conditional_state: configpkg.ConditionalState,

/// Set to false once we've created at least one surface. This
/// never goes true again. This can be used by surfaces to determine
/// if they are the first surface.
first: bool = true,

/// Local Unix-domain socket transport for the Agent Control CLI (`adeck +ctl`), when enabled.
agent_ipc: ?*agentipcpkg.Server = null,

/// Stable apprt pointer used to marshal Agent Control requests onto the app thread.
agent_ipc_rt_app: ?*apprt.App = null,

/// Avoid retrying a failed IPC startup on every app tick.
agent_ipc_attempted: bool = false,

/// In-flight approval requests for risky agent capabilities (run_command,
/// close_terminal), keyed by a monotonic id. When the server thread needs
/// human approval it registers an `ApprovalReq` here and blocks on it (on the
/// server thread — never the app thread), the app thread fires an
/// `agent_approval` action up to the host so it can show a prompt, and the
/// host resolves it via `ghostty_app_complete_agent_approval` which calls
/// `completeApproval`. Guarded by `approvals_mutex`.
pending_approvals: std.AutoHashMapUnmanaged(u64, *ApprovalReq) = .{},
approvals_mutex: std.Io.Mutex = .init,
approval_next_id: std.atomic.Value(u64) = .init(1),

pub const CreateError = Allocator.Error || font.SharedGridSet.InitError;

/// Create a new app instance. This returns a stable pointer to the app
/// instance which is required for callbacks.
pub fn create(alloc: Allocator) CreateError!*App {
    var app = try alloc.create(App);
    errdefer alloc.destroy(app);
    try app.init(alloc);

    // If font discovery supports warmup, then we call it. Some font
    // mechanisms (e.g. CoreText) have a multi-millisecond one-time cost
    // on startup.
    if (comptime @hasDecl(font.Discover, "warmup")) {
        if (std.Thread.spawn(
            .{},
            font.Discover.warmup,
            .{},
        )) |thr| thr.detach() else |err| {
            log.warn("font warmup thread spawn failed err={}", .{err});
        }
    }

    // Same for the renderer's graphics API (e.g. Metal), which pays
    // one-time framework initialization costs on first use.
    if (comptime @hasDecl(renderer.Device, "warmup")) {
        if (std.Thread.spawn(
            .{},
            renderer.Device.warmup,
            .{},
        )) |thr| thr.detach() else |err| {
            log.warn("renderer warmup thread spawn failed err={}", .{err});
        }
    }

    return app;
}

/// Initialize the main app instance. This creates the main window, sets
/// up the renderer state, compiles the shaders, etc. This is the primary
/// "startup" logic.
///
/// After calling this function, well behaved apprts should then call
/// `focusEvent` to set the initial focus state of the app.
pub fn init(
    self: *App,
    alloc: Allocator,
) CreateError!void {
    var font_grid_set = try font.SharedGridSet.init(alloc);
    errdefer font_grid_set.deinit();

    self.* = .{
        .alloc = alloc,
        .surfaces = .empty,
        .mailbox = .{},
        .font_grid_set = font_grid_set,
        .device = null,
        .config_conditional_state = .{},
    };
}

pub fn deinit(self: *App) void {
    // Wake approvals before joining IPC request threads: a request may be
    // blocked waiting for a decision and must be released before server destroy.
    self.approvals_mutex.lockUncancelable(global.io());
    var approvals = self.pending_approvals.valueIterator();
    while (approvals.next()) |req_ptr| req_ptr.*.done.set(global.io());
    self.approvals_mutex.unlock(global.io());

    if (self.agent_ipc) |server| {
        server.destroy();
        self.agent_ipc = null;
    }

    self.approvals_mutex.lockUncancelable(global.io());
    self.pending_approvals.deinit(self.alloc);
    self.approvals_mutex.unlock(global.io());

    // Clean up all our surfaces
    for (self.surfaces.items) |surface| surface.deinit();
    self.surfaces.deinit(self.alloc);

    // Clean up our font group cache
    // We should have zero items in the grid set at this point because
    // destroy only gets called when the app is shutting down and this
    // should gracefully close all surfaces.
    assert(self.font_grid_set.count() == 0);
    self.font_grid_set.deinit();

    // Clean up our render device. This must happen after all surfaces
    // are gone since their renderers borrow it.
    if (self.device) |dev| dev.deinit(self.alloc);
}

pub fn destroy(self: *App) void {
    // Deinitialize the app
    self.deinit();

    // Free the app memory
    self.alloc.destroy(self);
}

/// Tick ticks the app loop. This will drain our mailbox and process those
/// events. This should be called by the application runtime on every loop
/// tick.
pub fn tick(self: *App, rt_app: *apprt.App) !void {
    // Start the private Agent Control IPC transport if enabled.
    self.ensureAgentIpc(rt_app);

    // Drain our mailbox
    try self.drainMailbox(rt_app);

    // Advance short-lived history command-line flashes.
    for (self.surfaces.items) |rt_surface| rt_surface.core().tickBlockHighlight();
}

/// Start the private Agent Control Unix socket once the apprt is available.
fn ensureAgentIpc(self: *App, rt_app: *apprt.App) void {
    if (self.agent_ipc != null or !rt_app.config.@"agent-api") return;
    if (self.agent_ipc_attempted) return;
    self.agent_ipc_attempted = true;
    self.agent_ipc_rt_app = rt_app;
    self.agent_ipc = agentipcpkg.Server.create(self.alloc, .{
        .agent_ctx = self,
        .agent_dispatch_fn = agentIpcDispatch,
        .agent_approve_fn = agentIpcApprove,
    }) catch |err| {
        log.warn("Agent Control IPC failed to start err={}", .{err});
        return;
    };
}

/// Marshal one IPC capability request onto the app thread.
fn agentIpcDispatch(
    ctx: ?*anyopaque,
    arena: Allocator,
    name: []const u8,
    params: []const u8,
) agentipcpkg.Server.AgentResult {
    const self: *App = @ptrCast(@alignCast(ctx orelse return .{ .err = "no app context" }));
    const rt_app = self.agent_ipc_rt_app orelse return .{ .err = "no app context" };
    var req: AgentCapReq = .{ .name = name, .params = params, .arena = arena };
    const mailbox: Mailbox = .{ .rt_app = rt_app, .mailbox = &self.mailbox };
    _ = mailbox.push(.{ .agent_capability = &req }, .{ .forever = {} });
    req.done.waitUncancelable(global.io());
    return .{ .result = req.result, .err = req.err };
}

fn agentIpcApprove(
    ctx: ?*anyopaque,
    capability: [:0]const u8,
    detail: [:0]const u8,
) bool {
    const self: *App = @ptrCast(@alignCast(ctx orelse return false));
    return self.requestApproval(capability, detail, approval_timeout_ns);
}

/// How long a risky-capability approval prompt waits for a human before it is
/// automatically denied, so an unanswered prompt can't wedge an agent forever.
const approval_timeout_ns: u64 = 5 * std.time.ns_per_min;

/// Find a core surface by its stable id. Must be called on the app thread.
fn findSurfaceById(self: *App, id: u64) ?*Surface {
    for (self.surfaces.items) |rt_surface| {
        const surface = rt_surface.core();
        if (surface.id == id) return surface;
    }
    return null;
}

/// Serialize a single surface as a JSON object into `w`. When `include_body`
/// is true the (potentially large) plain-text and styled-HTML of the visible
/// viewport are included; when false only the lightweight metadata (id, title,
/// pwd, cols, rows, total) is emitted, which is what `list_terminals` uses.
/// Used by the agent capability layer so the
/// mutex/terminal-read dance lives in exactly one place.
fn buildSurfaceJson(
    arena: Allocator,
    w: *std.Io.Writer,
    surface: *Surface,
    include_body: bool,
    include_html: bool,
) !void {
    // Read all terminal-protected state under a single lock.
    surface.renderer_state.mutex.lockUncancelable(global.io());
    const t = surface.renderer_state.terminal;
    const cols = t.cols;
    const rows = t.rows;
    const total = t.screens.active.pages.scrollbar().total;
    const pwd: ?[]const u8 = if (t.getPwd()) |p|
        try arena.dupe(u8, p)
    else
        null;
    var text: []const u8 = "";
    var html: []const u8 = "";
    if (include_body) {
        text = t.plainString(arena) catch |err| {
            surface.renderer_state.mutex.unlock(global.io());
            return err;
        };
        if (include_html) {
            // Styled HTML of the visible viewport so a client can reproduce the
            // terminal's colors and text attributes 1:1 (see dumpHtml).
            const screen = t.screens.active;
            const html_tl = screen.pages.getTopLeft(.viewport);
            const html_br = screen.pages.getBottomRight(.viewport) orelse html_tl;
            html = dumpHtml(arena, t, html_tl, html_br) catch |err| {
                surface.renderer_state.mutex.unlock(global.io());
                return err;
            };
        }
    }
    surface.renderer_state.mutex.unlock(global.io());

    const title = surface.rt_surface.getTitle();

    // The id is emitted as a string: surface ids are u64 timestamps that
    // exceed JavaScript's safe-integer range (2^53), so a numeric JSON
    // value would be silently rounded by the browser's JSON.parse.
    try w.writeAll("{\"id\":");
    try w.print("\"{d}\"", .{surface.id});
    try w.writeAll(",\"title\":");
    try writeJsonString(w, if (title) |v| v else "");
    try w.writeAll(",\"pwd\":");
    try writeJsonString(w, if (pwd) |v| v else "");
    try w.writeAll(",\"cols\":");
    try w.print("{d}", .{cols});
    try w.writeAll(",\"rows\":");
    try w.print("{d}", .{rows});
    try w.writeAll(",\"total\":");
    try w.print("{d}", .{total});
    if (include_body) {
        try w.writeAll(",\"text\":");
        try writeJsonString(w, text);
        if (include_html) {
            try w.writeAll(",\"html\":");
            try writeJsonString(w, html);
        }
    }
    try w.writeByte('}');
}
/// Render an inclusive pin range of `t` as styled HTML using Ghostty's own
/// terminal formatter, so Agent Control clients can reproduce the terminal's
/// colors and text attributes (bold/italic/underline/...) faithfully. Palette
/// colors are emitted directly as RGB so the markup is self-contained when
/// injected via innerHTML. The result is allocated in `arena`; the caller must
/// hold the renderer mutex.
fn dumpHtml(
    arena: Allocator,
    t: *terminalpkg.Terminal,
    tl: terminalpkg.Pin,
    br: terminalpkg.Pin,
) ![]const u8 {
    var buf: std.Io.Writer.Allocating = .init(arena);
    var formatter: terminalpkg.formatter.ScreenFormatter = .init(t.screens.active, .{
        .emit = .html,
        .unwrap = false,
        .trim = true,
        .palette = &t.colors.palette.current,
        .background = t.colors.background.get(),
        .foreground = t.colors.foreground.get(),
    });
    formatter.content = .{ .selection = terminalpkg.Selection.init(tl, br, false) };
    formatter.format(&buf.writer) catch return error.OutOfMemory;
    return buf.written();
}

fn buildScrollJson(
    arena: Allocator,
    surface: *Surface,
    offset: usize,
    rows: usize,
    include_html: bool,
) ![]const u8 {
    surface.renderer_state.mutex.lockUncancelable(global.io());
    defer surface.renderer_state.mutex.unlock(global.io());

    const t = surface.renderer_state.terminal;
    const screen = t.screens.active;
    const total = screen.pages.scrollbar().total;

    // Clamp the requested window to the available history.
    var text: []const u8 = "";
    var html: []const u8 = "";
    var start = offset;
    if (start < total and rows > 0) {
        const end = @min(start + rows, total) - 1; // inclusive bottom row
        const tl = screen.pages.pin(.{ .screen = .{ .x = 0, .y = @intCast(start) } });
        const br = screen.pages.pin(.{ .screen = .{ .x = 0, .y = @intCast(end) } });
        if (tl != null and br != null) {
            var buf: std.Io.Writer.Allocating = .init(arena);
            try screen.dumpString(&buf.writer, .{
                .tl = tl.?,
                .br = br.?,
                .unwrap = false,
            });
            text = buf.written();
            if (include_html) {
                // Styled HTML of the same range for a 1:1 remote rendering.
                html = try dumpHtml(arena, t, tl.?, br.?);
            }
        }
    } else {
        start = total;
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"id\":");
    try w.print("\"{d}\"", .{surface.id}); // surface ids exceed JavaScript safe integers
    try w.writeAll(",\"offset\":");
    try w.print("{d}", .{start});
    try w.writeAll(",\"rows\":");
    try w.print("{d}", .{rows});
    try w.writeAll(",\"total\":");
    try w.print("{d}", .{total});
    try w.writeAll(",\"text\":");
    try writeJsonString(w, text);
    if (include_html) {
        try w.writeAll(",\"html\":");
        try writeJsonString(w, html);
    }
    try w.writeByte('}');
    return out.written();
}

// === Agent capability layer (the "open capability" surface) ===
//
// `dispatchCapability` is the SINGLE control center: every agent capability
// call from the private Unix-socket CLI transport arrives here as one
// `agent_capability` mailbox message and is executed on the app thread, one at
// a time. This structural serialization is what prevents simultaneous agents
// from interleaving control of the terminal — no extra locking is needed.

/// Parsed capability parameters. All string fields borrow from the request
/// arena (valid for the life of the dispatch).
const CapParams = struct {
    surface_id: ?[]const u8 = null,
    text: ?[]const u8 = null,
    command: ?[]const u8 = null,
    direction: ?[]const u8 = null,
    index: ?i64 = null,
    offset: ?i64 = null,
    rows: ?i64 = null,
    include_html: bool = false,
    expected_foreground_pid: ?i64 = null,
};

/// Handle an `agent_capability` request on the app thread. Fills in
/// `req.result` (JSON) on success or `req.err` (message) on failure.
fn dispatchCapability(self: *App, rt_app: *apprt.App, req: *AgentCapReq) void {
    defer req.done.set(global.io());

    const parsed = std.json.parseFromSlice(CapParams, req.arena, req.params, .{
        .ignore_unknown_fields = true,
    }) catch {
        req.err = "invalid JSON parameters";
        return;
    };
    defer parsed.deinit();
    const p = parsed.value;

    req.result = self.runCapability(rt_app, req.arena, req.name, p) catch |err| {
        req.err = switch (err) {
            error.UnknownCapability => "unknown capability",
            error.MissingSurfaceId => "missing required parameter: surface_id",
            error.SurfaceNotFound => "no terminal with that surface_id",
            error.MissingParam => "missing a required parameter",
            error.InvalidAction => "invalid terminal action",
            error.NoSurfaces => "no terminals are open",
            error.AgentProcessChanged => "agent_process_changed",
            else => "internal error running capability",
        };
        return;
    };
}

/// The set of well-known capability errors we translate into agent-facing
/// messages. `runCapability` may also surface other errors from terminal
/// internals (e.g. serializing the screen); those are caught by the `else`
/// branch in `dispatchCapability`, so `runCapability` returns `anyerror`.
const CapabilityError = error{
    UnknownCapability,
    MissingSurfaceId,
    SurfaceNotFound,
    MissingParam,
    InvalidAction,
    NoSurfaces,
    AgentProcessChanged,
} || Allocator.Error || std.Io.Writer.Error;

/// Look up the target surface for a capability that requires `surface_id`.
fn capSurface(self: *App, p: CapParams) CapabilityError!*Surface {
    const sid = p.surface_id orelse return error.MissingSurfaceId;
    const id = std.fmt.parseInt(u64, sid, 10) catch return error.SurfaceNotFound;
    return self.findSurfaceById(id) orelse error.SurfaceNotFound;
}

/// Run a binding action string (e.g. "new_tab", "new_split:right") on a
/// surface. Centralizes the parse + perform used by the lifecycle capabilities.
fn capPerform(surface: *Surface, action_str: []const u8) CapabilityError!void {
    const action = input.Binding.Action.parse(action_str) catch return error.InvalidAction;
    _ = surface.performBindingAction(action) catch return error.InvalidAction;
}

/// Execute a single capability, returning its JSON result allocated in `arena`.
/// Runs on the app thread. Risky capabilities are approval-gated *before* they
/// reach here (on the transport thread), so by the time we run one it is either
/// safe or already approved.
fn runCapability(
    self: *App,
    rt_app: *apprt.App,
    arena: Allocator,
    name: []const u8,
    p: CapParams,
) anyerror![]const u8 {
    if (capabilitypkg.Registry.find(name) == null) return error.UnknownCapability;

    if (std.mem.eql(u8, name, "list_terminals")) {
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        try w.writeAll("{\"terminals\":[");
        for (self.surfaces.items, 0..) |rt_surface, i| {
            if (i > 0) try w.writeByte(',');
            try buildSurfaceJson(arena, w, rt_surface.core(), false, false);
        }
        try w.writeAll("]}");
        return out.written();
    }

    if (std.mem.eql(u8, name, "read_screen")) {
        const surface = try self.capSurface(p);
        var out: std.Io.Writer.Allocating = .init(arena);
        try buildSurfaceJson(arena, &out.writer, surface, true, p.include_html);
        return out.written();
    }

    if (std.mem.eql(u8, name, "read_scrollback")) {
        const surface = try self.capSurface(p);
        const offset: usize = if (p.offset) |o| @intCast(@max(o, 0)) else 0;
        const rows: usize = if (p.rows) |r| @intCast(@max(r, 1)) else 40;
        return buildScrollJson(arena, surface, offset, rows, p.include_html);
    }

    if (std.mem.eql(u8, name, "get_terminal_details")) {
        const surface = try self.capSurface(p);
        const pwd = (surface.pwd(arena) catch null);
        const pid = surface.getProcessInfo(.foreground_pid) orelse 0;
        const tty = surface.getProcessInfo(.tty_name) orelse "";
        const title = surface.rt_surface.getTitle();

        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        try w.writeAll("{\"id\":");
        try w.print("\"{d}\"", .{surface.id});
        try w.writeAll(",\"title\":");
        try writeJsonString(w, if (title) |v| v else "");
        try w.writeAll(",\"pwd\":");
        try writeJsonString(w, if (pwd) |v| v else "");
        try w.writeAll(",\"pid\":");
        try w.print("{d}", .{pid});
        try w.writeAll(",\"tty\":");
        try writeJsonString(w, tty);
        try w.writeByte('}');
        return out.written();
    }

    if (std.mem.eql(u8, name, "send_text")) {
        const surface = try self.capSurface(p);
        const text = p.text orelse return error.MissingParam;
        surface.writeText(text) catch return error.InvalidAction;
        return arena.dupe(u8, "{\"ok\":true}");
    }

    if (std.mem.eql(u8, name, "send_agent_message") or
        std.mem.eql(u8, name, "paste_agent_message") or
        std.mem.eql(u8, name, "submit_agent_message") or
        std.mem.eql(u8, name, "interrupt_agent") or
        std.mem.eql(u8, name, "read_agent_screen") or
        std.mem.eql(u8, name, "send_agent_keys"))
    {
        return self.runAgentScopedCapability(arena, name, p);
    }

    if (std.mem.eql(u8, name, "run_command")) {
        // Risky: already approved on the transport thread by the time we run.
        const surface = try self.capSurface(p);
        const command = p.command orelse return error.MissingParam;
        surface.unlatchPendingEscapeAtPrompt() catch return error.InvalidAction;
        surface.writeText(command) catch return error.InvalidAction;
        surface.writeText("\r") catch return error.InvalidAction;
        return arena.dupe(u8, "{\"ok\":true}");
    }

    if (std.mem.eql(u8, name, "focus_terminal")) {
        const surface = try self.capSurface(p);
        _ = rt_app.performAction(
            .{ .surface = surface },
            .present_terminal,
            {},
        ) catch return error.InvalidAction;
        return arena.dupe(u8, "{\"ok\":true}");
    }

    if (std.mem.eql(u8, name, "new_window")) {
        // Prefer inheriting from the given surface; otherwise use any live one
        // for context (new_window forwards to the app when performed on a
        // surface). With zero surfaces there is nothing to drive it from.
        const surface = self.capSurface(p) catch blk: {
            if (self.surfaces.items.len == 0) return error.NoSurfaces;
            break :blk self.surfaces.items[0].core();
        };
        try capPerform(surface, "new_window");
        return arena.dupe(u8, "{\"ok\":true}");
    }

    if (std.mem.eql(u8, name, "new_tab")) {
        const surface = try self.capSurface(p);
        try capPerform(surface, "new_tab");
        return arena.dupe(u8, "{\"ok\":true}");
    }

    if (std.mem.eql(u8, name, "new_split")) {
        const surface = try self.capSurface(p);
        const dir = p.direction orelse "right";
        const action_str = try std.fmt.allocPrint(arena, "new_split:{s}", .{dir});
        try capPerform(surface, action_str);
        return arena.dupe(u8, "{\"ok\":true}");
    }

    if (std.mem.eql(u8, name, "goto_tab")) {
        const surface = try self.capSurface(p);
        const idx = p.index orelse return error.MissingParam;
        const action_str = try std.fmt.allocPrint(arena, "goto_tab:{d}", .{idx});
        try capPerform(surface, action_str);
        return arena.dupe(u8, "{\"ok\":true}");
    }

    if (std.mem.eql(u8, name, "close_terminal")) {
        // Risky: already approved on the transport thread.
        const surface = try self.capSurface(p);
        try capPerform(surface, "close_surface");
        return arena.dupe(u8, "{\"ok\":true}");
    }

    return error.UnknownCapability;
}

fn runAgentScopedCapability(
    self: *App,
    arena: Allocator,
    name: []const u8,
    p: CapParams,
) CapabilityError![]const u8 {
    const surface = try self.capSurface(p);
    const expected = p.expected_foreground_pid orelse return error.MissingParam;
    if (!capabilitypkg.Registry.foregroundProcessMatches(expected, surface.getProcessInfo(.foreground_pid))) return error.AgentProcessChanged;

    if (std.mem.eql(u8, name, "read_agent_screen")) {
        // Visible viewport as plain text so callers can perceive launch
        // blockers (trust/login/menu prompts) before delivering any input.
        surface.renderer_state.mutex.lockUncancelable(global.io());
        const text = surface.renderer_state.terminal.plainString(arena) catch {
            surface.renderer_state.mutex.unlock(global.io());
            return error.InvalidAction;
        };
        surface.renderer_state.mutex.unlock(global.io());
        var out: std.Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("{\"ok\":true,\"text\":");
        try writeJsonString(&out.writer, text);
        try out.writer.writeByte('}');
        return out.written();
    }

    if (std.mem.eql(u8, name, "send_agent_keys")) {
        // Raw key bytes for recognized launch prompts (a menu key, a carriage
        // return). Deliberately NOT paste-framed: a bracketed paste does not
        // trigger TUI menu shortcuts. Kept tiny so it cannot carry a message.
        const keys = p.text orelse return error.MissingParam;
        if (keys.len == 0 or keys.len > 16) return error.MissingParam;
        surface.writeText(keys) catch return error.InvalidAction;
        return arena.dupe(u8, "{\"ok\":true}");
    }

    if (std.mem.eql(u8, name, "send_agent_message") or
        std.mem.eql(u8, name, "paste_agent_message"))
    {
        const text = p.text orelse return error.MissingParam;
        // Use terminal paste semantics so multiline messages are framed with
        // bracketed-paste markers when the agent requests them.
        surface.textCallback(text) catch return error.InvalidAction;
        if (std.mem.eql(u8, name, "paste_agent_message")) {
            return arena.dupe(u8, "{\"ok\":true}");
        }
    }

    if (std.mem.eql(u8, name, "send_agent_message") or
        std.mem.eql(u8, name, "submit_agent_message"))
    {
        // Paste and submit are separate capabilities, so this carriage return
        // cannot be coalesced into the bracketed-paste payload. Write the exact
        // terminal byte instead of routing through keybindings or an enhanced
        // keyboard protocol; Trae otherwise leaves the text in its composer.
        surface.writeText("\r") catch return error.InvalidAction;
    } else if (std.mem.eql(u8, name, "interrupt_agent")) {
        // Send Escape (0x1b) instead of Ctrl-C (0x03) so interactive CLI Agents
        // (Antigravity, Claude Code, Codex, Cursor, Gemini, OpenCode, TraeCLI)
        // cancel the active turn or prompt without triggering Ctrl-C CLI exit.
        surface.writeText(&.{0x1b}) catch return error.InvalidAction;
    } else {
        return error.UnknownCapability;
    }
    return arena.dupe(u8, "{\"ok\":true}");
}

pub fn dispatchChannelCapability(
    self: *App,
    name: []const u8,
    params: []const u8,
) ![]const u8 {
    if (capabilitypkg.Registry.risk(name) != .agent_scoped) return error.ChannelCapabilityDenied;

    var arena_state = std.heap.ArenaAllocator.init(self.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try std.json.parseFromSlice(CapParams, arena, params, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const result = try self.runAgentScopedCapability(arena, name, parsed.value);
    return self.alloc.dupe(u8, result);
}

// === Agent capability approval (risky actions) ===

/// Called on a transport (server) thread when a risky capability needs human
/// approval. Registers an `ApprovalReq`, wakes the app thread to show the
/// prompt, and blocks (on THIS thread — never the app thread) until the host
/// resolves it or the timeout elapses. Returns true if approved.
pub fn requestApproval(
    self: *App,
    capability: [:0]const u8,
    detail: [:0]const u8,
    timeout_ns: u64,
) bool {
    var req: ApprovalReq = .{
        .id = self.approval_next_id.fetchAdd(1, .monotonic),
        .capability = capability,
        .detail = detail,
    };

    // Register before notifying so the completion can always find it.
    self.approvals_mutex.lockUncancelable(global.io());
    self.pending_approvals.put(self.alloc, req.id, &req) catch {
        self.approvals_mutex.unlock(global.io());
        return false;
    };
    self.approvals_mutex.unlock(global.io());

    // Ask the app thread to surface the prompt (fire-and-forget for it).
    const mailbox: Mailbox = .{ .rt_app = self.agent_ipc_rt_app.?, .mailbox = &self.mailbox };
    _ = mailbox.push(.{ .agent_approval_notify = &req }, .{ .forever = {} });

    // Block this thread until the host decides or we time out.
    req.done.waitTimeout(global.io(), .{ .duration = .{ .raw = .fromNanoseconds(timeout_ns), .clock = .awake } }) catch {};

    // Deregister (idempotent: completeApproval may have already removed it).
    self.approvals_mutex.lockUncancelable(global.io());
    _ = self.pending_approvals.remove(req.id);
    self.approvals_mutex.unlock(global.io());

    return req.approved;
}

/// App-thread handler for `agent_approval_notify`: forward to the host apprt as
/// an `agent_approval` action so it can show a native prompt. Returns
/// immediately; the actual wait is on the requesting IPC thread.
fn notifyApproval(self: *App, rt_app: *apprt.App, req: *ApprovalReq) void {
    _ = self;
    _ = rt_app.performAction(.app, .agent_approval, .{
        .id = req.id,
        .capability = req.capability,
        .detail = req.detail,
    }) catch |err| {
        // If the host can't show a prompt, fail safe by denying now so the
        // requesting thread doesn't wait for the full timeout.
        log.warn("agent approval notify failed err={}", .{err});
        req.approved = false;
        req.done.set(global.io());
    };
}

/// Resolve a pending approval request (called from the host via the
/// `ghostty_app_complete_agent_approval` C export, on the app/UI thread).
pub fn completeApproval(self: *App, id: u64, approved: bool) void {
    self.approvals_mutex.lockUncancelable(global.io());
    const req = self.pending_approvals.get(id);
    if (req != null) _ = self.pending_approvals.remove(id);
    self.approvals_mutex.unlock(global.io());

    if (req) |r| {
        r.approved = approved;
        r.done.set(global.io());
    }
}

/// Write a JSON-escaped string (including surrounding quotes) to the writer.
fn writeJsonString(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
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

/// Update the configuration associated with the app. This can only be
/// called from the main thread. The caller owns the config memory. The
/// memory can be freed immediately when this returns.
pub fn updateConfig(self: *App, rt_app: *apprt.App, config: *const Config) !void {
    // Go through and update all of the surface configurations.
    for (self.surfaces.items) |surface| {
        try surface.core().handleMessage(.{ .change_config = config });
    }

    // Apply our conditional state. If we fail to apply the conditional state
    // then we log and attempt to move forward with the old config.
    // We only apply this to the app-level config because the surface
    // config applies its own conditional state.
    var applied_: ?configpkg.Config = config.changeConditionalState(
        self.config_conditional_state,
    ) catch |err| err: {
        log.warn("failed to apply conditional state to config err={}", .{err});
        break :err null;
    };
    defer if (applied_) |*c| c.deinit();
    const applied: *const configpkg.Config = if (applied_) |*c| c else config;

    // Notify the apprt that the app has changed configuration.
    _ = try rt_app.performAction(
        .app,
        .config_change,
        .{ .config = applied },
    );
}

/// Add an initialized surface. This is really only for the runtime
/// implementations to call and should NOT be called by general app users.
/// The surface must be from the pool.
pub fn addSurface(
    self: *App,
    rt_surface: *apprt.Surface,
) Allocator.Error!void {
    try self.surfaces.append(self.alloc, rt_surface);

    // Since we have non-zero surfaces, we can cancel the quit timer.
    // It is up to the apprt if there is a quit timer at all and if it
    // should be canceled.
    _ = rt_surface.rtApp().performAction(
        .app,
        .quit_timer,
        .stop,
    ) catch |err| {
        log.warn("error stopping quit timer err={}", .{err});
    };
}

/// Delete the surface from the known surface list. This will NOT call the
/// destructor or free the memory.
pub fn deleteSurface(self: *App, rt_surface: *apprt.Surface) void {
    // If this surface is the focused surface then we need to clear it.
    // There was a bug where we relied on hasSurface to return false and
    // just let focused surface be but the allocator was reusing addresses
    // after free and giving false positives, so we must clear it.
    if (self.focused_surface) |focused| {
        if (focused == rt_surface.core()) {
            self.focused_surface = null;
        }
    }

    var i: usize = 0;
    while (i < self.surfaces.items.len) {
        if (self.surfaces.items[i] == rt_surface) {
            _ = self.surfaces.swapRemove(i);
            continue;
        }

        i += 1;
    }

    // If we have no surfaces, we can start the quit timer. It is up to the
    // apprt to determine if this is necessary.
    if (self.surfaces.items.len == 0) _ = rt_surface.rtApp().performAction(
        .app,
        .quit_timer,
        .start,
    ) catch |err| {
        log.warn("error starting quit timer err={}", .{err});
    };
}

/// The last focused surface. This is only valid while on the main thread
/// before tick is called.
pub fn focusedSurface(self: *const App) ?*Surface {
    const surface = self.focused_surface orelse return null;
    if (!self.hasSurface(surface)) return null;
    return surface;
}

/// Returns true if confirmation is needed to quit the app. It is up to
/// the apprt to call this.
pub fn needsConfirmQuit(self: *const App) bool {
    for (self.surfaces.items) |v| {
        if (v.core().needsConfirmQuit()) return true;
    }

    return false;
}

/// Drain the mailbox.
fn drainMailbox(self: *App, rt_app: *apprt.App) !void {
    while (self.mailbox.pop(global.io())) |message| {
        if (comptime std.log.logEnabled(.debug, .app)) {
            switch (message) {
                // these tend to be way too verbose for normal debugging
                else => log.debug("mailbox message={t}", .{message}),
            }
        }
        switch (message) {
            .open_config => |v| try self.performAction(
                rt_app,
                .{
                    .open_config = switch (v) {
                        .os_open => .os_open,
                        .new_window => .new_window,
                    },
                },
            ),
            .new_window => |msg| try self.newWindow(rt_app, msg),
            .close => |surface| self.closeSurface(surface),
            .surface_message => |msg| try self.surfaceMessage(msg.surface, msg.message),
            .agent_capability => |req| self.dispatchCapability(rt_app, req),
            .agent_approval_notify => |req| self.notifyApproval(rt_app, req),

            // If we're quitting, then we set the quit flag and stop
            // draining the mailbox immediately. This lets us defer
            // mailbox processing to the next tick so that the apprt
            // can try to quit as quickly as possible.
            .quit => {
                log.info("quit message received, short circuiting mailbox drain", .{});
                try self.performAction(rt_app, .quit);
                return;
            },
        }
    }
}

pub fn closeSurface(self: *App, surface: *Surface) void {
    if (!self.hasSurface(surface)) return;
    surface.close();
}

pub fn focusSurface(self: *App, surface: *Surface) void {
    if (!self.hasSurface(surface)) return;
    self.focused_surface = surface;
}

/// Create a new window
pub fn newWindow(self: *App, rt_app: *apprt.App, msg: Message.NewWindow) !void {
    const target: apprt.Target = target: {
        const parent = msg.parent orelse break :target .app;
        if (self.hasSurface(parent)) break :target .{ .surface = parent };
        break :target .app;
    };

    _ = try rt_app.performAction(
        target,
        .new_window,
        {},
    );
}

/// Handle an app-level focus event. This should be called whenever
/// the focus state of the entire app containing Ghostty changes.
/// This is separate from surface focus events. See the `focused`
/// field for more information.
pub fn focusEvent(self: *App, focused: bool) void {
    // Prevent redundant focus events
    if (self.focused == focused) return;

    log.debug("focus event focused={}", .{focused});
    self.focused = focused;
}

/// Handle a key event at the app-scope. If this key event is used,
/// this will return true and the caller shouldn't continue processing
/// the event. If the event is not used, this will return false.
///
/// If the app currently has focus then all key events are processed.
/// If the app does not have focus then only global key events are
/// processed.
pub fn keyEvent(
    self: *App,
    rt_app: *apprt.App,
    event: input.KeyEvent,
) bool {
    switch (event.action) {
        // We don't care about key release events.
        .release => return false,

        // Continue processing key press events.
        .press, .repeat => {},
    }

    // Get the keybind entry for this event. We don't support key sequences
    // so we can look directly in the top-level set.
    const entry = rt_app.config.keybind.set.getEvent(event) orelse return false;
    const leaf: input.Binding.Set.GenericLeaf = switch (entry.value_ptr.*) {
        // Sequences aren't supported. Our configuration parser verifies
        // this for global keybinds but we may still get an entry for
        // a non-global keybind.
        .leader => return false,

        // Leaf entries are good
        inline .leaf, .leaf_chained => |leaf| leaf.generic(),
    };
    const actions: []const input.Binding.Action = leaf.actionsSlice();
    assert(actions.len > 0);

    // If we aren't focused, then we only process global keybinds.
    if (!self.focused and !leaf.flags.global) return false;

    // Global keybinds are done using performAll so that they
    // can target all surfaces too.
    if (leaf.flags.global) {
        self.performAllChainedAction(rt_app, actions);
        return true;
    }

    // Must be focused to process non-global keybinds
    assert(self.focused);
    assert(!leaf.flags.global);

    // If we are focused, then we process keybinds only if they are
    // app-scoped. Otherwise, we do nothing. Surface-scoped should
    // be processed by Surface.keyEvent. For chained actions, all
    // actions must be app-scoped.
    for (actions) |action| if (action.scoped(.app) == null) return false;
    for (actions) |action| {
        self.performAction(
            rt_app,
            action.scoped(.app).?,
        ) catch |err| {
            log.warn("error performing app keybind action action={s} err={}", .{
                @tagName(action),
                err,
            });
        };
    }

    return true;
}

/// Call to notify Ghostty that the color scheme for the app has changed.
/// "Color scheme" in this case refers to system themes such as "light/dark".
pub fn colorSchemeEvent(
    self: *App,
    rt_app: *apprt.App,
    scheme: apprt.ColorScheme,
) !void {
    const new_scheme: configpkg.ConditionalState.Theme = switch (scheme) {
        .light => .light,
        .dark => .dark,
    };

    // If our scheme didn't change, then we don't do anything.
    if (self.config_conditional_state.theme == new_scheme) return;

    // Setup our conditional state which has the current color theme.
    self.config_conditional_state.theme = new_scheme;

    // Request our configuration be reloaded because the new scheme may
    // impact the colors of the app.
    _ = try rt_app.performAction(
        .app,
        .reload_config,
        .{ .soft = true },
    );
}

/// Perform a binding action. This only accepts actions that are scoped
/// to the app. Callers can use performAllAction to perform any action
/// and any non-app-scoped actions will be performed on all surfaces.
pub fn performAction(
    self: *App,
    rt_app: *apprt.App,
    action: input.Binding.Action.Scoped(.app),
) !void {
    switch (action) {
        .unbind => unreachable,
        .ignore => {},
        .quit => _ = try rt_app.performAction(.app, .quit, {}),
        .new_window => _ = try self.newWindow(rt_app, .{ .parent = null }),
        .open_config => |v| _ = try rt_app.performAction(
            .app,
            .open_config,
            switch (v) {
                .os_open => .os_open,
                .new_window => .new_window,
            },
        ),
        .reload_config => _ = try rt_app.performAction(.app, .reload_config, .{}),
        .close_all_windows => _ = try rt_app.performAction(.app, .close_all_windows, {}),
        .toggle_quick_terminal => _ = try rt_app.performAction(.app, .toggle_quick_terminal, {}),
        .toggle_visibility => _ = try rt_app.performAction(.app, .toggle_visibility, {}),
        .check_for_updates => _ = try rt_app.performAction(.app, .check_for_updates, {}),
        .show_gtk_inspector => _ = try rt_app.performAction(.app, .show_gtk_inspector, {}),
        .undo => _ = try rt_app.performAction(.app, .undo, {}),

        .redo => _ = try rt_app.performAction(.app, .redo, {}),
    }
}

/// Performs a chained action. We will continue executing each action
/// even if there is a failure in a prior action.
pub fn performAllChainedAction(
    self: *App,
    rt_app: *apprt.App,
    actions: []const input.Binding.Action,
) void {
    for (actions) |action| {
        self.performAllAction(rt_app, action) catch |err| {
            log.warn("error performing chained action action={s} err={}", .{
                @tagName(action),
                err,
            });
        };
    }
}

/// Perform an app-wide binding action. If the action is surface-specific
/// then it will be performed on all surfaces. To perform only app-scoped
/// actions, use performAction.
pub fn performAllAction(
    self: *App,
    rt_app: *apprt.App,
    action: input.Binding.Action,
) !void {
    switch (action.scope()) {
        // App-scoped actions are handled by the app so that they aren't
        // repeated for each surface (since each surface forwards
        // app-scoped actions back up).
        .app => try self.performAction(
            rt_app,
            action.scoped(.app).?, // asserted through the scope match
        ),

        // Surface-scoped actions are performed on all surfaces. Errors
        // are logged but processing continues.
        .surface => for (self.surfaces.items) |surface| {
            _ = surface.core().performBindingAction(action) catch |err| {
                log.warn("error performing binding action on surface id={x} err={}", .{
                    surface.core().id,
                    err,
                });
            };
        },
    }
}

/// Handle a window message
fn surfaceMessage(self: *App, surface: *Surface, msg: apprt.surface.Message) !void {
    // We want to ensure our window is still active. Window messages
    // are quite rare and we normally don't have many windows so we do
    // a simple linear search here.
    if (self.hasSurface(surface)) {
        try surface.handleMessage(msg);
    }

    // Window was not found, it probably quit before we handled the message.
    // Not a problem.
}

fn hasSurface(self: *const App, surface: *const Surface) bool {
    for (self.surfaces.items) |v| {
        if (v.core() == surface) return true;
    }

    return false;
}

/// Search for a surface by a 64 bit unique ID.
pub fn findSurfaceByID(self: *const App, id: u64) ?*Surface {
    for (self.surfaces.items) |v| {
        const surface: *Surface = v.core();
        if (surface.id == id) return surface;
    }

    return null;
}

/// The message types that can be sent to the app thread.
pub const Message = union(enum) {
    // Open the configuration file
    open_config: OpenConfig,

    /// Create a new terminal window.
    new_window: NewWindow,

    /// Close a surface. This notifies the runtime that a surface
    /// should close.
    close: *Surface,

    /// Quit
    quit: void,

    /// A message for a specific surface.
    surface_message: struct {
        surface: *Surface,
        message: apprt.surface.Message,
    },

    /// Redraw a surface. This only has an effect for runtimes that
    /// use single-threaded draws. To redraw a surface for all runtimes,
    /// wake up the renderer thread. The renderer thread will send this
    /// message if it needs to.
    /// An agent capability request (the terminal's "open capability" surface).
    /// Posted by the Unix-socket MCP transport thread
    /// and processed here on the app thread — the single control center that
    /// serializes all agent control. The posting thread blocks on `done`.
    agent_capability: *AgentCapReq,

    /// Ask the host to show an approval prompt for a risky agent capability.
    /// Fire-and-forget from the app thread's perspective: it forwards to the
    /// apprt as an `agent_approval` action and returns immediately. The actual
    /// wait happens on the server thread (see `ApprovalReq`).
    agent_approval_notify: *ApprovalReq,

    const NewWindow = struct {
        /// The parent surface
        parent: ?*Surface = null,
    };

    pub const OpenConfig = enum {
        /// Open the config in the OS default editor.
        os_open,
        /// Open the config in a new window using $EDITOR or $VISUAL
        new_window,
    };
};

/// A request to run one agent capability. Posted by a transport thread; the
/// capability `name` and raw JSON `params` are borrowed for the lifetime of
/// the request (the transport thread blocks on `done`). The handler writes the
/// JSON result (on success) or an error message into the request `arena`.
pub const AgentCapReq = struct {
    /// Capability name (e.g. "list_terminals"). Borrowed.
    name: []const u8,
    /// Raw JSON text of the capability arguments. Borrowed.
    params: []const u8,
    /// Arena owned by the transport thread; results are allocated here.
    arena: Allocator,
    done: std.Io.Event = .unset,
    /// JSON result on success, or null if `err` is set.
    result: ?[]const u8 = null,
    /// A short error message on failure (surfaced to the agent), or null.
    err: ?[]const u8 = null,
};

/// An in-flight human-approval request for a risky agent capability. Created
/// and owned by the IPC transport thread, which blocks on `done` until
/// the host resolves the prompt. `description` is a localized-by-the-host key
/// hint plus the human-facing command text; it is borrowed for the request's
/// lifetime.
pub const ApprovalReq = struct {
    id: u64,
    /// The capability being gated (e.g. "run_command"). Borrowed.
    capability: [:0]const u8,
    /// A human-facing detail for the prompt (e.g. the command text). Borrowed.
    detail: [:0]const u8,
    done: std.Io.Event = .unset,
    approved: bool = false,
};

/// Mailbox is the way that other threads send the app thread messages.
pub const Mailbox = struct {
    /// The type used for sending messages to the app thread.
    pub const Queue = BlockingQueue(Message, 64);

    rt_app: *apprt.App,
    mailbox: *Queue,

    /// Send a message to the surface.
    pub fn push(self: Mailbox, msg: Message, timeout: Queue.Timeout) Queue.Size {
        const result = self.mailbox.push(global.io(), msg, timeout);

        // Wake up our app loop
        self.rt_app.wakeup();

        return result;
    }
};

// Wasm API.
pub const Wasm = if (!builtin.target.isWasm()) struct {} else struct {
    const wasm = @import("os/wasm.zig");
    const alloc = wasm.alloc;

    // export fn app_new(config: *Config) ?*App {
    //     return app_new_(config) catch |err| { log.err("error initializing app err={}", .{err});
    //         return null;
    //     };
    // }
    //
    // fn app_new_(config: *Config) !*App {
    //     const app = try App.create(alloc, config);
    //     errdefer app.destroy();
    //
    //     const result = try alloc.create(App);
    //     result.* = app;
    //     return result;
    // }
    //
    // export fn app_free(ptr: ?*App) void {
    //     if (ptr) |v| {
    //         v.destroy();
    //         alloc.destroy(v);
    //     }
    // }
};
