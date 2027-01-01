//! Local Agent Control CLI (`adeck +ctl`).
//!
//! Sends a single capability request to the running Adeck instance over its
//! private per-user Unix-domain sockets and prints the result to stdout:
//! - Terminal commands talk to the Zig core socket (`adeck-<uid>.ctl.sock`).
//! - `agent` and `daemon` commands talk to the macOS app host socket
//!   (`adeck-<uid>.agent.sock`).
//!
//! When `--surface` is omitted, defaults to `$GHOSTTY_SURFACE_ID` so agents
//! running inside an Adeck terminal automatically target their own surface.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Action = @import("../cli.zig").ghostty.Action;
const agentipc = @import("../agentipc.zig");
const args = @import("args.zig");
const global = @import("../global.zig");

const log = std.log.scoped(.ctl);
const max_response_bytes = 8 * 1024 * 1024;

pub const Options = struct {
    pub fn deinit(self: Options) void {
        _ = self;
    }

    pub fn help(self: Options) !void {
        _ = self;
        return Action.help_error;
    }
};

const TargetSocket = enum {
    terminal,
    agent,
};

const BuiltRequest = struct {
    socket: TargetSocket = .terminal,
    capability: []const u8,
    params_json: []const u8,
    plain_text_field: ?[]const u8 = null,
};

/// Control the running Adeck terminal, live Agents, and AdeckDaemon from the command line.
///
/// Usage:
///   adeck +ctl <command> [options] [args...]
///
/// Terminal commands:
///   list                                   List open terminal surfaces
///   details [--surface <id>]               Get metadata (title, pwd, pid, tty)
///   read [--surface <id>] [--offset <n>] [--rows <n>] [--html] [--plain]
///                                          Read visible screen or scrollback window
///   send [--surface <id>] <text...>        Type text without pressing Enter
///   run [--surface <id>] <command...>      Run a command (requires in-app approval)
///   focus [--surface <id>]                 Focus/raise a terminal surface
///   new-window [--surface <id>]            Open a new terminal window
///   new-tab [--surface <id>]               Open a new tab in the surface's window
///   split [--surface <id>] [--direction right|down|left|up]
///                                          Split a terminal surface (default: right)
///   goto-tab [--surface <id>] <index>      Switch to a 1-based tab index
///   close [--surface <id>]                 Close a terminal surface (requires approval)
///
/// Agent commands (inter-agent query, messaging & management):
///   agent list [--workspace <path>] [--source <src>] [--status <status>]
///                                          List open Agents across terminals
///   agent read [<target>]                  Read an Agent's status, reply, prompts & screen tail
///   agent send <target> [--force] [--wait] [--timeout <sec>] <message...>
///                                          Send a message to another open Agent
///   agent launch --agent <id> [--cwd <path>] [--model <id>] [--mode default|plan|chat]
///                [--resume <session_id>] [--effort <level>] [--task <text>]
///                                          Launch a new interactive Agent in Adeck
///   agent interrupt <target>               Send Ctrl-C to a live Agent
///   agent close <target>                   Close a live Agent session (requires approval)
///   agent resolve-prompt <prompt_id> --decision allow|always|deny|answer [--answer <text>]
///                                          Resolve an open Agent approval/question prompt
///   agent sessions [--workspace <path>] [--query <text>] [--agent <id>] [--limit <n>]
///                                          Query recent/resumable local Agent sessions
///   agent catalog                          List installed Agent engines and models
///
/// AdeckDaemon / Bot commands (alias: `dm`):
///   daemon status                          Show AdeckDaemon active run, driver & children
///   daemon bots                            List configured Adeck Bots (`id`, `name`, `title`, `mention`)
///   daemon list [--bot <id|name>] [--limit <n>]
///                                          List Bot conversations
///   daemon read [--bot <id|name>] [--conversation <id>] [--limit <n>]
///                                          Read messages, actions & children of a conversation
///   daemon send [--bot <id|name>] [--conversation <id>] [--new] [--title <text>] [--wait] [--timeout <sec>] <message...>
///                                          Send a message/task to a Bot conversation
///   daemon stop [--bot <id|name>] [--conversation <id>]
///                                          Cancel an active AdeckDaemon run
///
/// Bot management & execution commands (alias: `bots`):
///   bot list [--all]                       List configured Adeck Bots (pass `--all` to include disabled)
///   bot show <bot>                         Show full Bot profile (`system_prompt`, `soul`, defaults)
///   bot create <name> [--title <text>] [--description <text>]
///              [--system-prompt <text> | --system-prompt-file <path>] [--soul <text>]
///              [--target <id>] [--executor <cli>] [--model <id>] [--effort <level>]
///              [--permission-mode <mode>] [--workspace <path>] [--disabled]
///                                          Create a new Adeck Bot
///   bot update <bot> [--title <text>] [--description <text>]
///              [--system-prompt <text> | --system-prompt-file <path>] [--soul <text>]
///              [--target <id>] [--executor <cli>] [--model <id>] [--effort <level>]
///              [--permission-mode <mode>] [--workspace <path>]
///              [--enable | --disable] [--clear-executor] [--clear-model]
///              [--clear-effort] [--clear-permission-mode] [--clear-workspace]
///                                          Partially update an existing Bot profile
///   bot delete <bot>                       Delete a custom Bot (reassigns schedules to `@assistant`)
///   bot conversations [<bot>] [--limit <n>]
///                                          List conversations for a Bot (or all Bots)
///   bot read [<bot>] [--conversation <id>] [--limit <n>]
///                                          Read messages, actions & children of a Bot conversation
///   bot send <bot> [--conversation <id>] [--new] [--title <text>] [--wait] [--timeout <sec>] <message...>
///                                          Send a prompt/task to a Bot
///   bot stop [<bot>] [--conversation <id>] Cancel an active run for a Bot or conversation
///   bot rename-conversation <conversation_id> <title...>
///                                          Rename a Bot conversation
///   bot delete-conversation <conversation_id>
///                                          Delete a Bot conversation
///   bot channels [<bot>]                   List messaging channels (optionally filtered to a Bot)
///   bot bind-channel <channel_id> (<bot> | --unbind)
///                                          Bind or unbind a messaging channel to a Bot
///   bot schedules [<bot>]                  List scheduled tasks (optionally filtered to a Bot)
///   bot run-schedule <job_id>              Trigger a scheduled task immediately
///   bot delete-schedule <job_id>           Delete a scheduled task
///
/// Config / Settings commands (alias: `settings`):
///   config list [--category <cat>] [--query <text>]
///                                          List all configurable Adeck settings & current values
///   config get <key>                       Read a setting's current value, default & effect timing
///   config set <key> <value...>            Update a setting (applies immediately or warns if restart required)
///   config reset <key>                     Reset a setting back to its default value
///   config reload                          Reload terminal configuration from disk
///
/// Sub Project commands (aliases: `subprojects`, `sub-project`, `sub-projects`):
///   subproject list [--workspace <path>] [--surface <id>]
///                                          List configured sub projects for a workspace
///   subproject add <path> [--name <alias>] [--allow-missing] [--workspace <path>] [--surface <id>]
///                                          Link a folder into `.adeck/sub_projects.conf`
///   subproject remove <target> [--workspace <path>] [--surface <id>]
///                                          Unlink a sub project by name or path (keeps folder on disk)
///   subproject rename <target> [<new-name...>] [--clear] [--workspace <path>] [--surface <id>]
///                                          Set or clear a sub project display alias
///
/// Git Worktree commands (aliases: `worktrees`, `wt`):
///   worktree list [--repo <name|path>] [--workspace <path>] [--surface <id>]
///                                          List Git worktrees, active tabs & live Agents (supports sub projects)
///   worktree create <branch> [--base <ref>] [--path <dir>] [--repo <name|path>] [--workspace <path>]
///                   [--open] [--agent <id>] [--model <id>] [--mode default|plan|chat]
///                   [--effort <level>] [--task <text>] [--run-setup] [--surface <id>]
///                                          Create an isolated worktree (safely escaping nested sub projects) and optionally open/launch an Agent
///   worktree open <target> [--new-tab] [--agent <id>] [--model <id>] [--mode default|plan|chat]
///                 [--effort <level>] [--task <text>] [--run-setup] [--repo <name|path>]
///                 [--workspace <path>] [--surface <id>]
///                                          Focus an open worktree tab, open a new tab, or launch an Agent inside it
///   worktree remove <target> [--force] [--close-tabs] [--delete-branch] [--repo <name|path>]
///                   [--workspace <path>] [--surface <id>]
///                                          Safely remove a linked worktree (guards main worktree, active tabs & dirty files)
///   worktree prune [--repo <name|path>] [--workspace <path>] [--surface <id>]
///                                          Prune stale Git worktree metadata
///
/// Agent Hooks commands (alias: `hook`):
///   hooks status [--source <src>] [--installed-only] [--json]
///                                          Inspect hook status, detected CLI versions & policy conflicts
///   hooks repair                           Verify and repair hooks/plugins for all installed Agent CLIs
///
/// When `--surface` or `<target>` is omitted, `$GHOSTTY_SURFACE_ID` is used automatically.
pub fn run(alloc: Allocator) !u8 {
    var iter = try args.argsIterator(alloc, global.args());
    defer iter.deinit();

    var raw_args: std.ArrayList([]const u8) = .empty;
    defer raw_args.deinit(alloc);
    while (iter.next()) |arg| {
        try raw_args.append(alloc, arg);
    }

    if (raw_args.items.len == 0 or
        std.mem.eql(u8, raw_args.items[0], "--help") or
        std.mem.eql(u8, raw_args.items[0], "-h") or
        std.mem.eql(u8, raw_args.items[0], "help"))
    {
        return Action.help_error;
    }

    const env_surface = global.environ().getAlloc(alloc, "GHOSTTY_SURFACE_ID") catch null;
    defer if (env_surface) |s| alloc.free(s);

    var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const caller_cwd: ?[]const u8 = if (std.Io.Dir.cwd().realPathFile(global.io(), ".", &cwd_buf)) |len|
        cwd_buf[0..len]
    else |_|
        null;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const built = buildRequestWithCwd(arena, raw_args.items, env_surface, caller_cwd) catch |err| switch (err) {
        error.HelpRequested => return Action.help_error,
        error.MissingSurface => {
            std.debug.print("adeck +ctl: missing --surface <id> (and GHOSTTY_SURFACE_ID is not set).\n", .{});
            return 2;
        },
        error.InvalidArguments => {
            std.debug.print("adeck +ctl: invalid arguments. Run `adeck +ctl --help` for usage.\n", .{});
            return 2;
        },
        error.UnknownCommand => {
            std.debug.print("adeck +ctl: unknown command '{s}'. Run `adeck +ctl --help` for usage.\n", .{raw_args.items[0]});
            return 2;
        },
        else => return err,
    };

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = switch (built.socket) {
        .terminal => agentipc.socketPath(&path_buf),
        .agent => agentipc.agentSocketPath(&path_buf),
    } orelse return 1;

    const wire_request = try encodeWireRequest(arena, built.capability, built.params_json);
    const wire_response = sendRequest(arena, path, wire_request) catch |err| {
        log.warn("Agent Control IPC request failed err={}", .{err});
        std.debug.print(
            "adeck +ctl: could not connect to a running Adeck with Agent Control enabled.\n" ++
                "Make sure Adeck is running and `agent-api = true` (Settings > Terminal).\n",
            .{},
        );
        return 1;
    };

    return emitResponse(arena, wire_response, built.plain_text_field);
}

const BuildError = error{
    HelpRequested,
    MissingSurface,
    InvalidArguments,
    UnknownCommand,
} || Allocator.Error || std.Io.Writer.Error;

fn buildRequest(
    arena: Allocator,
    argv: []const []const u8,
    env_surface: ?[]const u8,
) BuildError!BuiltRequest {
    return buildRequestWithCwd(arena, argv, env_surface, null);
}

fn buildRequestWithCwd(
    arena: Allocator,
    argv: []const []const u8,
    env_surface: ?[]const u8,
    caller_cwd: ?[]const u8,
) BuildError!BuiltRequest {
    if (argv.len == 0) return error.HelpRequested;
    const cmd = argv[0];
    const rest = argv[1..];

    if (std.mem.eql(u8, cmd, "agent")) {
        return buildAgentRequest(arena, rest, env_surface);
    }
    if (std.mem.eql(u8, cmd, "daemon") or std.mem.eql(u8, cmd, "dm")) {
        return buildDaemonRequest(arena, rest, env_surface);
    }
    if (std.mem.eql(u8, cmd, "bot") or std.mem.eql(u8, cmd, "bots")) {
        return buildBotRequest(arena, rest, env_surface, caller_cwd);
    }
    if (std.mem.eql(u8, cmd, "config") or std.mem.eql(u8, cmd, "settings")) {
        return buildConfigRequest(arena, rest);
    }
    if (std.mem.eql(u8, cmd, "subproject") or
        std.mem.eql(u8, cmd, "subprojects") or
        std.mem.eql(u8, cmd, "sub-project") or
        std.mem.eql(u8, cmd, "sub-projects"))
    {
        return buildSubProjectRequest(arena, rest, env_surface, caller_cwd);
    }
    if (std.mem.eql(u8, cmd, "worktree") or
        std.mem.eql(u8, cmd, "worktrees") or
        std.mem.eql(u8, cmd, "wt"))
    {
        return buildWorktreeRequest(arena, rest, env_surface, caller_cwd);
    }
    if (std.mem.eql(u8, cmd, "hooks") or std.mem.eql(u8, cmd, "hook")) {
        return buildHooksRequest(arena, rest);
    }

    var surface: ?[]const u8 = null;
    var direction: ?[]const u8 = null;
    var offset: ?i64 = null;
    var rows: ?i64 = null;
    var include_html = false;
    var plain = false;
    var positionals: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    var literal_rest = false;
    while (i < rest.len) : (i += 1) {
        const arg = rest[i];
        if (!literal_rest) {
            if (std.mem.eql(u8, arg, "--")) {
                literal_rest = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                return error.HelpRequested;
            }
            if (parseFlagValue(rest, &i, "--surface", "-s")) |val| {
                surface = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--direction", "-d")) |val| {
                direction = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--offset", null)) |val| {
                offset = std.fmt.parseInt(i64, val, 10) catch return error.InvalidArguments;
                continue;
            }
            if (parseFlagValue(rest, &i, "--rows", null)) |val| {
                rows = std.fmt.parseInt(i64, val, 10) catch return error.InvalidArguments;
                continue;
            }
            if (std.mem.eql(u8, arg, "--html")) {
                include_html = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--plain")) {
                plain = true;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "-")) {
                return error.InvalidArguments;
            }
        }
        try positionals.append(arena, arg);
    }

    const resolved_surface = nonEmpty(surface) orelse nonEmpty(env_surface);

    if (std.mem.eql(u8, cmd, "list") or std.mem.eql(u8, cmd, "list-terminals")) {
        if (positionals.items.len != 0) return error.InvalidArguments;
        return .{ .capability = "list_terminals", .params_json = "{}" };
    }

    if (std.mem.eql(u8, cmd, "details") or std.mem.eql(u8, cmd, "get-terminal-details")) {
        const sid = resolved_surface orelse return error.MissingSurface;
        return .{
            .capability = "get_terminal_details",
            .params_json = try encodeSurfaceOnly(arena, sid),
        };
    }

    if (std.mem.eql(u8, cmd, "read") or std.mem.eql(u8, cmd, "read-screen") or std.mem.eql(u8, cmd, "read-scrollback")) {
        const sid = resolved_surface orelse return error.MissingSurface;
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        try w.writeAll("{\"surface_id\":");
        try writeJsonString(w, sid);
        if (include_html) {
            try w.writeAll(",\"include_html\":true");
        }
        const is_scrollback = std.mem.eql(u8, cmd, "read-scrollback") or offset != null or rows != null;
        if (is_scrollback) {
            if (offset) |o| try w.print(",\"offset\":{d}", .{o});
            if (rows) |r| try w.print(",\"rows\":{d}", .{r});
        }
        try w.writeByte('}');
        return .{
            .capability = if (is_scrollback) "read_scrollback" else "read_screen",
            .params_json = out.written(),
            .plain_text_field = if (plain) "text" else null,
        };
    }

    if (std.mem.eql(u8, cmd, "send") or std.mem.eql(u8, cmd, "send-text")) {
        const sid = resolved_surface orelse return error.MissingSurface;
        if (positionals.items.len == 0) return error.InvalidArguments;
        const text = try std.mem.join(arena, " ", positionals.items);
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        try w.writeAll("{\"surface_id\":");
        try writeJsonString(w, sid);
        try w.writeAll(",\"text\":");
        try writeJsonString(w, text);
        try w.writeByte('}');
        return .{ .capability = "send_text", .params_json = out.written() };
    }

    if (std.mem.eql(u8, cmd, "run") or std.mem.eql(u8, cmd, "run-command")) {
        const sid = resolved_surface orelse return error.MissingSurface;
        if (positionals.items.len == 0) return error.InvalidArguments;
        const command = try std.mem.join(arena, " ", positionals.items);
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        try w.writeAll("{\"surface_id\":");
        try writeJsonString(w, sid);
        try w.writeAll(",\"command\":");
        try writeJsonString(w, command);
        try w.writeByte('}');
        return .{ .capability = "run_command", .params_json = out.written() };
    }

    if (std.mem.eql(u8, cmd, "focus") or std.mem.eql(u8, cmd, "focus-terminal")) {
        const sid = resolved_surface orelse return error.MissingSurface;
        return .{
            .capability = "focus_terminal",
            .params_json = try encodeSurfaceOnly(arena, sid),
        };
    }

    if (std.mem.eql(u8, cmd, "new-window")) {
        return .{
            .capability = "new_window",
            .params_json = if (resolved_surface) |sid|
                try encodeSurfaceOnly(arena, sid)
            else
                "{}",
        };
    }

    if (std.mem.eql(u8, cmd, "new-tab")) {
        const sid = resolved_surface orelse return error.MissingSurface;
        return .{
            .capability = "new_tab",
            .params_json = try encodeSurfaceOnly(arena, sid),
        };
    }

    if (std.mem.eql(u8, cmd, "split") or std.mem.eql(u8, cmd, "new-split")) {
        const sid = resolved_surface orelse return error.MissingSurface;
        const dir = direction orelse (if (positionals.items.len > 0) positionals.items[0] else "right");
        if (!std.mem.eql(u8, dir, "right") and
            !std.mem.eql(u8, dir, "down") and
            !std.mem.eql(u8, dir, "left") and
            !std.mem.eql(u8, dir, "up"))
        {
            return error.InvalidArguments;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        try w.writeAll("{\"surface_id\":");
        try writeJsonString(w, sid);
        try w.writeAll(",\"direction\":");
        try writeJsonString(w, dir);
        try w.writeByte('}');
        return .{ .capability = "new_split", .params_json = out.written() };
    }

    if (std.mem.eql(u8, cmd, "goto-tab")) {
        const sid = resolved_surface orelse return error.MissingSurface;
        if (positionals.items.len != 1) return error.InvalidArguments;
        const idx = std.fmt.parseInt(i64, positionals.items[0], 10) catch return error.InvalidArguments;
        if (idx < 1) return error.InvalidArguments;
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        try w.writeAll("{\"surface_id\":");
        try writeJsonString(w, sid);
        try w.print(",\"index\":{d}}}", .{idx});
        return .{ .capability = "goto_tab", .params_json = out.written() };
    }

    if (std.mem.eql(u8, cmd, "close") or std.mem.eql(u8, cmd, "close-terminal")) {
        const sid = resolved_surface orelse return error.MissingSurface;
        return .{
            .capability = "close_terminal",
            .params_json = try encodeSurfaceOnly(arena, sid),
        };
    }

    return error.UnknownCommand;
}

fn buildAgentRequest(
    arena: Allocator,
    argv: []const []const u8,
    env_surface: ?[]const u8,
) BuildError!BuiltRequest {
    if (argv.len == 0 or
        std.mem.eql(u8, argv[0], "--help") or
        std.mem.eql(u8, argv[0], "-h") or
        std.mem.eql(u8, argv[0], "help"))
    {
        return error.HelpRequested;
    }

    const sub = argv[0];
    const rest = argv[1..];
    const caller_sid = nonEmpty(env_surface);

    var workspace: ?[]const u8 = null;
    var source: ?[]const u8 = null;
    var status: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var agent_id: ?[]const u8 = null;
    var cwd: ?[]const u8 = null;
    var model_id: ?[]const u8 = null;
    var mode: ?[]const u8 = null;
    var task: ?[]const u8 = null;
    var resume_session: ?[]const u8 = null;
    var effort: ?[]const u8 = null;
    var query: ?[]const u8 = null;
    var decision: ?[]const u8 = null;
    var answer: ?[]const u8 = null;
    var limit: ?i64 = null;
    var timeout_sec: ?i64 = null;
    var force = false;
    var wait = false;
    var positionals: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    var literal_rest = false;
    while (i < rest.len) : (i += 1) {
        const arg = rest[i];
        if (!literal_rest) {
            if (std.mem.eql(u8, arg, "--")) {
                literal_rest = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                return error.HelpRequested;
            }
            if (parseFlagValue(rest, &i, "--workspace", "-w")) |val| {
                workspace = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--source", null)) |val| {
                source = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--status", null)) |val| {
                status = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--target", "-t")) |val| {
                target = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--surface", "-s")) |val| {
                target = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--agent", "-a")) |val| {
                agent_id = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--agent-id", null)) |val| {
                agent_id = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--cwd", null)) |val| {
                cwd = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--model", "-m")) |val| {
                model_id = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--model-id", null)) |val| {
                model_id = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--mode", null)) |val| {
                mode = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--task", null)) |val| {
                task = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--resume", null)) |val| {
                resume_session = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--effort", null)) |val| {
                effort = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--query", "-q")) |val| {
                query = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--decision", null)) |val| {
                decision = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--answer", null)) |val| {
                answer = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--limit", null)) |val| {
                limit = std.fmt.parseInt(i64, val, 10) catch return error.InvalidArguments;
                continue;
            }
            if (parseFlagValue(rest, &i, "--timeout", null)) |val| {
                timeout_sec = std.fmt.parseInt(i64, val, 10) catch return error.InvalidArguments;
                continue;
            }
            if (std.mem.eql(u8, arg, "--force")) {
                force = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--wait")) {
                wait = true;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "-")) {
                return error.InvalidArguments;
            }
        }
        try positionals.append(arena, arg);
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;

    if (std.mem.eql(u8, sub, "list")) {
        if (positionals.items.len != 0) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        if (workspace) |v| try obj.fieldString("workspace", v);
        if (source) |v| try obj.fieldString("source", v);
        if (status) |v| try obj.fieldString("status", v);
        if (caller_sid) |v| try obj.fieldString("caller_surface_id", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "agent_list", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "read")) {
        const resolved_target = nonEmpty(target) orelse
            (if (positionals.items.len > 0) nonEmpty(positionals.items[0]) else null) orelse
            caller_sid orelse return error.MissingSurface;
        if (positionals.items.len > 1) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("target", resolved_target);
        if (caller_sid) |v| try obj.fieldString("caller_surface_id", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "agent_read", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "send")) {
        var resolved_target = nonEmpty(target);
        var msg_parts = positionals.items;
        if (resolved_target == null) {
            if (msg_parts.len < 2) return error.InvalidArguments;
            resolved_target = msg_parts[0];
            msg_parts = msg_parts[1..];
        } else if (msg_parts.len == 0) {
            return error.InvalidArguments;
        }
        const message = try std.mem.join(arena, " ", msg_parts);
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("target", resolved_target.?);
        try obj.fieldString("message", message);
        if (force) try obj.fieldBool("force", true);
        if (wait) try obj.fieldBool("wait", true);
        if (timeout_sec) |sec| {
            if (sec <= 0) return error.InvalidArguments;
            try obj.fieldInt("timeout_ms", sec * 1000);
        }
        if (caller_sid) |v| try obj.fieldString("caller_surface_id", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "agent_send", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "launch")) {
        const resolved_agent = nonEmpty(agent_id) orelse return error.InvalidArguments;
        const resolved_task: ?[]const u8 = if (task) |t|
            t
        else if (positionals.items.len > 0)
            try std.mem.join(arena, " ", positionals.items)
        else
            null;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("agent_id", resolved_agent);
        if (cwd) |v| try obj.fieldString("cwd", v);
        if (model_id) |v| try obj.fieldString("model_id", v);
        if (mode) |v| try obj.fieldString("mode", v);
        if (resolved_task) |v| try obj.fieldString("task", v);
        if (resume_session) |v| try obj.fieldString("resume_session_id", v);
        if (effort) |v| try obj.fieldString("reasoning_effort", v);
        if (caller_sid) |v| try obj.fieldString("caller_surface_id", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "agent_launch", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "interrupt")) {
        const resolved_target = nonEmpty(target) orelse
            (if (positionals.items.len == 1) nonEmpty(positionals.items[0]) else null) orelse
            return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("target", resolved_target);
        if (caller_sid) |v| try obj.fieldString("caller_surface_id", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "agent_interrupt", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "close")) {
        const resolved_target = nonEmpty(target) orelse
            (if (positionals.items.len == 1) nonEmpty(positionals.items[0]) else null) orelse
            return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("target", resolved_target);
        if (caller_sid) |v| try obj.fieldString("caller_surface_id", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "agent_close", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "resolve-prompt")) {
        if (positionals.items.len != 1) return error.InvalidArguments;
        const resolved_decision = nonEmpty(decision) orelse return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("prompt_id", positionals.items[0]);
        try obj.fieldString("decision", resolved_decision);
        if (answer) |v| try obj.fieldString("answer", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "agent_resolve_prompt", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "sessions")) {
        if (positionals.items.len != 0) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        if (workspace) |v| try obj.fieldString("workspace", v);
        if (query) |v| try obj.fieldString("query", v);
        if (agent_id) |v| try obj.fieldString("agent_id", v);
        if (limit) |v| try obj.fieldInt("limit", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "agent_sessions", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "catalog")) {
        if (positionals.items.len != 0) return error.InvalidArguments;
        return .{ .socket = .agent, .capability = "agent_catalog", .params_json = "{}" };
    }

    return error.UnknownCommand;
}

fn buildDaemonRequest(
    arena: Allocator,
    argv: []const []const u8,
    env_surface: ?[]const u8,
) BuildError!BuiltRequest {
    if (argv.len == 0 or
        std.mem.eql(u8, argv[0], "--help") or
        std.mem.eql(u8, argv[0], "-h") or
        std.mem.eql(u8, argv[0], "help"))
    {
        return error.HelpRequested;
    }

    const sub = argv[0];
    const rest = argv[1..];
    const caller_sid = nonEmpty(env_surface);

    var bot_target: ?[]const u8 = null;
    var conversation_id: ?[]const u8 = null;
    var title: ?[]const u8 = null;
    var limit: ?i64 = null;
    var timeout_sec: ?i64 = null;
    var new_conversation = false;
    var wait = false;
    var positionals: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    var literal_rest = false;
    while (i < rest.len) : (i += 1) {
        const arg = rest[i];
        if (!literal_rest) {
            if (std.mem.eql(u8, arg, "--")) {
                literal_rest = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                return error.HelpRequested;
            }
            if (parseFlagValue(rest, &i, "--bot", "-b")) |val| {
                bot_target = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--conversation", "-c")) |val| {
                conversation_id = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--title", null)) |val| {
                title = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--limit", null)) |val| {
                limit = std.fmt.parseInt(i64, val, 10) catch return error.InvalidArguments;
                continue;
            }
            if (parseFlagValue(rest, &i, "--timeout", null)) |val| {
                timeout_sec = std.fmt.parseInt(i64, val, 10) catch return error.InvalidArguments;
                continue;
            }
            if (std.mem.eql(u8, arg, "--new")) {
                new_conversation = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--wait")) {
                wait = true;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "-")) {
                return error.InvalidArguments;
            }
        }
        try positionals.append(arena, arg);
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;

    if (std.mem.eql(u8, sub, "status")) {
        if (positionals.items.len != 0) return error.InvalidArguments;
        return .{ .socket = .agent, .capability = "daemon_status", .params_json = "{}" };
    }

    if (std.mem.eql(u8, sub, "bots")) {
        if (positionals.items.len != 0) return error.InvalidArguments;
        return .{ .socket = .agent, .capability = "daemon_bots", .params_json = "{}" };
    }

    if (std.mem.eql(u8, sub, "list")) {
        if (positionals.items.len != 0) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        if (bot_target) |v| try obj.fieldString("bot", v);
        if (limit) |v| try obj.fieldInt("limit", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "daemon_list", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "read")) {
        const resolved_conv = nonEmpty(conversation_id) orelse
            (if (positionals.items.len == 1) nonEmpty(positionals.items[0]) else null);
        if (positionals.items.len > 1) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        if (bot_target) |v| try obj.fieldString("bot", v);
        if (resolved_conv) |v| try obj.fieldString("conversation_id", v);
        if (limit) |v| try obj.fieldInt("limit", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "daemon_read", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "send")) {
        if (positionals.items.len == 0) return error.InvalidArguments;
        const message = try std.mem.join(arena, " ", positionals.items);
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("message", message);
        if (bot_target) |v| try obj.fieldString("bot", v);
        if (conversation_id) |v| try obj.fieldString("conversation_id", v);
        if (new_conversation) try obj.fieldBool("new_conversation", true);
        if (title) |v| try obj.fieldString("title", v);
        if (wait) try obj.fieldBool("wait", true);
        if (timeout_sec) |sec| {
            if (sec <= 0) return error.InvalidArguments;
            try obj.fieldInt("timeout_ms", sec * 1000);
        }
        if (caller_sid) |v| try obj.fieldString("caller_surface_id", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "daemon_send", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "stop")) {
        const resolved_conv = nonEmpty(conversation_id) orelse
            (if (positionals.items.len == 1) nonEmpty(positionals.items[0]) else null);
        if (positionals.items.len > 1) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        if (bot_target) |v| try obj.fieldString("bot", v);
        if (resolved_conv) |v| try obj.fieldString("conversation_id", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "daemon_stop", .params_json = out.written() };
    }

    return error.UnknownCommand;
}

fn buildBotRequest(
    arena: Allocator,
    argv: []const []const u8,
    env_surface: ?[]const u8,
    caller_cwd: ?[]const u8,
) BuildError!BuiltRequest {
    if (argv.len == 0 or
        std.mem.eql(u8, argv[0], "--help") or
        std.mem.eql(u8, argv[0], "-h") or
        std.mem.eql(u8, argv[0], "help"))
    {
        return error.HelpRequested;
    }

    const sub = argv[0];
    const rest = argv[1..];
    const caller_sid = nonEmpty(env_surface);

    var bot_target: ?[]const u8 = null;
    var conversation_id: ?[]const u8 = null;
    var title: ?[]const u8 = null;
    var description: ?[]const u8 = null;
    var system_prompt: ?[]const u8 = null;
    var system_prompt_file: ?[]const u8 = null;
    var soul: ?[]const u8 = null;
    var target_id: ?[]const u8 = null;
    var executor: ?[]const u8 = null;
    var model: ?[]const u8 = null;
    var effort: ?[]const u8 = null;
    var permission_mode: ?[]const u8 = null;
    var workspace: ?[]const u8 = null;
    var limit: ?i64 = null;
    var timeout_sec: ?i64 = null;
    var include_all = false;
    var enable_flag = false;
    var disable_flag = false;
    var clear_executor = false;
    var clear_model = false;
    var clear_effort = false;
    var clear_permission_mode = false;
    var clear_workspace = false;
    var new_conversation = false;
    var wait = false;
    var unbind = false;
    var positionals: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    var literal_rest = false;
    while (i < rest.len) : (i += 1) {
        const arg = rest[i];
        if (!literal_rest) {
            if (std.mem.eql(u8, arg, "--")) {
                literal_rest = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                return error.HelpRequested;
            }
            if (parseFlagValue(rest, &i, "--bot", "-b")) |val| {
                bot_target = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--conversation", "-c")) |val| {
                conversation_id = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--title", "-t")) |val| {
                title = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--description", "-d") orelse
                parseFlagValue(rest, &i, "--desc", null)) |val|
            {
                description = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--system-prompt", "-p") orelse
                parseFlagValue(rest, &i, "--prompt", null)) |val|
            {
                system_prompt = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--system-prompt-file", null) orelse
                parseFlagValue(rest, &i, "--prompt-file", null)) |val|
            {
                system_prompt_file = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--soul", null)) |val| {
                soul = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--target", null)) |val| {
                target_id = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--executor", "-e")) |val| {
                executor = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--model", "-m")) |val| {
                model = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--effort", null) orelse
                parseFlagValue(rest, &i, "--reasoning-effort", null)) |val|
            {
                effort = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--permission-mode", null) orelse
                parseFlagValue(rest, &i, "--mode", null)) |val|
            {
                permission_mode = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--workspace", "-w") orelse
                parseFlagValue(rest, &i, "--cwd", null)) |val|
            {
                workspace = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--limit", null)) |val| {
                limit = std.fmt.parseInt(i64, val, 10) catch return error.InvalidArguments;
                continue;
            }
            if (parseFlagValue(rest, &i, "--timeout", null)) |val| {
                timeout_sec = std.fmt.parseInt(i64, val, 10) catch return error.InvalidArguments;
                continue;
            }
            if (std.mem.eql(u8, arg, "--all") or std.mem.eql(u8, arg, "-a")) {
                include_all = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--enable") or std.mem.eql(u8, arg, "--enabled")) {
                enable_flag = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--disable") or std.mem.eql(u8, arg, "--disabled")) {
                disable_flag = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--clear-executor")) {
                clear_executor = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--clear-model")) {
                clear_model = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--clear-effort")) {
                clear_effort = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--clear-permission-mode") or std.mem.eql(u8, arg, "--clear-mode")) {
                clear_permission_mode = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--clear-workspace")) {
                clear_workspace = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--new")) {
                new_conversation = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--wait")) {
                wait = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--unbind")) {
                unbind = true;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "-")) {
                return error.InvalidArguments;
            }
        }
        try positionals.append(arena, arg);
    }

    if (enable_flag and disable_flag) return error.InvalidArguments;
    if (system_prompt != null and system_prompt_file != null) return error.InvalidArguments;

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;

    if (std.mem.eql(u8, sub, "list") or std.mem.eql(u8, sub, "ls")) {
        if (positionals.items.len != 0) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        if (include_all) try obj.fieldBool("include_disabled", true);
        try obj.end();
        return .{ .socket = .agent, .capability = "bot_list", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "show") or std.mem.eql(u8, sub, "get")) {
        const resolved_bot = nonEmpty(bot_target) orelse
            (if (positionals.items.len == 1) nonEmpty(positionals.items[0]) else null);
        if (resolved_bot == null or positionals.items.len > 1) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("bot", resolved_bot.?);
        try obj.end();
        return .{ .socket = .agent, .capability = "bot_show", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "create") or std.mem.eql(u8, sub, "add")) {
        const resolved_name = nonEmpty(bot_target) orelse
            (if (positionals.items.len == 1) nonEmpty(positionals.items[0]) else null);
        if (resolved_name == null or positionals.items.len > 1) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("name", resolved_name.?);
        if (title) |v| try obj.fieldString("title", v);
        if (description) |v| try obj.fieldString("description", v);
        if (system_prompt) |v| try obj.fieldString("system_prompt", v);
        if (system_prompt_file) |v| try obj.fieldString("system_prompt_file", v);
        if (soul) |v| try obj.fieldString("soul", v);
        if (target_id) |v| try obj.fieldString("default_target_id", v);
        if (executor) |v| try obj.fieldString("default_executor", v);
        if (model) |v| try obj.fieldString("default_model", v);
        if (effort) |v| try obj.fieldString("default_reasoning_effort", v);
        if (permission_mode) |v| try obj.fieldString("default_permission_mode", v);
        if (workspace) |v| try obj.fieldString("default_workspace", v);
        if (disable_flag) try obj.fieldBool("enabled", false);
        if (nonEmpty(caller_cwd)) |v| try obj.fieldString("caller_cwd", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "bot_create", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "update") or std.mem.eql(u8, sub, "edit") or std.mem.eql(u8, sub, "set")) {
        const resolved_bot = nonEmpty(bot_target) orelse
            (if (positionals.items.len == 1) nonEmpty(positionals.items[0]) else null);
        if (resolved_bot == null or positionals.items.len > 1) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("bot", resolved_bot.?);
        if (title) |v| try obj.fieldString("title", v);
        if (description) |v| try obj.fieldString("description", v);
        if (system_prompt) |v| try obj.fieldString("system_prompt", v);
        if (system_prompt_file) |v| try obj.fieldString("system_prompt_file", v);
        if (soul) |v| try obj.fieldString("soul", v);
        if (target_id) |v| try obj.fieldString("default_target_id", v);
        if (clear_executor) {
            try obj.fieldString("default_executor", "");
        } else if (executor) |v| {
            try obj.fieldString("default_executor", v);
        }
        if (clear_model) {
            try obj.fieldString("default_model", "");
        } else if (model) |v| {
            try obj.fieldString("default_model", v);
        }
        if (clear_effort) {
            try obj.fieldString("default_reasoning_effort", "");
        } else if (effort) |v| {
            try obj.fieldString("default_reasoning_effort", v);
        }
        if (clear_permission_mode) {
            try obj.fieldString("default_permission_mode", "");
        } else if (permission_mode) |v| {
            try obj.fieldString("default_permission_mode", v);
        }
        if (clear_workspace) {
            try obj.fieldString("default_workspace", "");
        } else if (workspace) |v| {
            try obj.fieldString("default_workspace", v);
        }
        if (enable_flag) try obj.fieldBool("enabled", true);
        if (disable_flag) try obj.fieldBool("enabled", false);
        if (nonEmpty(caller_cwd)) |v| try obj.fieldString("caller_cwd", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "bot_update", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "delete") or std.mem.eql(u8, sub, "rm") or std.mem.eql(u8, sub, "remove")) {
        const resolved_bot = nonEmpty(bot_target) orelse
            (if (positionals.items.len == 1) nonEmpty(positionals.items[0]) else null);
        if (resolved_bot == null or positionals.items.len > 1) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("bot", resolved_bot.?);
        try obj.end();
        return .{ .socket = .agent, .capability = "bot_delete", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "conversations") or
        std.mem.eql(u8, sub, "sessions") or
        std.mem.eql(u8, sub, "chats"))
    {
        if (positionals.items.len > 1) return error.InvalidArguments;
        const resolved_bot = nonEmpty(bot_target) orelse
            (if (positionals.items.len == 1) nonEmpty(positionals.items[0]) else null);
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        if (resolved_bot) |v| try obj.fieldString("bot", v);
        if (limit) |v| try obj.fieldInt("limit", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "daemon_list", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "read")) {
        if (positionals.items.len > 1) return error.InvalidArguments;
        const resolved_bot = nonEmpty(bot_target) orelse
            (if (positionals.items.len == 1) nonEmpty(positionals.items[0]) else null);
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        if (resolved_bot) |v| try obj.fieldString("bot", v);
        if (nonEmpty(conversation_id)) |v| try obj.fieldString("conversation_id", v);
        if (limit) |v| try obj.fieldInt("limit", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "daemon_read", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "send")) {
        var resolved_bot = nonEmpty(bot_target);
        var msg_slice = positionals.items;
        if (resolved_bot == null) {
            if (msg_slice.len < 2) return error.InvalidArguments;
            resolved_bot = nonEmpty(msg_slice[0]) orelse return error.InvalidArguments;
            msg_slice = msg_slice[1..];
        } else if (msg_slice.len == 0) {
            return error.InvalidArguments;
        }
        const message = try std.mem.join(arena, " ", msg_slice);
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("message", message);
        try obj.fieldString("bot", resolved_bot.?);
        if (conversation_id) |v| try obj.fieldString("conversation_id", v);
        if (new_conversation) try obj.fieldBool("new_conversation", true);
        if (title) |v| try obj.fieldString("title", v);
        if (wait) try obj.fieldBool("wait", true);
        if (timeout_sec) |sec| {
            if (sec <= 0) return error.InvalidArguments;
            try obj.fieldInt("timeout_ms", sec * 1000);
        }
        if (caller_sid) |v| try obj.fieldString("caller_surface_id", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "daemon_send", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "stop")) {
        if (positionals.items.len > 1) return error.InvalidArguments;
        const resolved_bot = nonEmpty(bot_target) orelse
            (if (positionals.items.len == 1) nonEmpty(positionals.items[0]) else null);
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        if (resolved_bot) |v| try obj.fieldString("bot", v);
        if (nonEmpty(conversation_id)) |v| try obj.fieldString("conversation_id", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "daemon_stop", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "rename-conversation") or std.mem.eql(u8, sub, "rename-session")) {
        const resolved_conv = nonEmpty(conversation_id) orelse
            (if (positionals.items.len >= 1) nonEmpty(positionals.items[0]) else null);
        if (resolved_conv == null) return error.InvalidArguments;
        const title_parts = if (nonEmpty(conversation_id) != null)
            positionals.items
        else
            positionals.items[1..];
        const resolved_title = nonEmpty(title) orelse
            (if (title_parts.len > 0) try std.mem.join(arena, " ", title_parts) else null);
        if (resolved_title == null) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("conversation_id", resolved_conv.?);
        try obj.fieldString("title", resolved_title.?);
        try obj.end();
        return .{ .socket = .agent, .capability = "bot_rename_conversation", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "delete-conversation") or
        std.mem.eql(u8, sub, "rm-conversation") or
        std.mem.eql(u8, sub, "delete-session"))
    {
        const resolved_conv = nonEmpty(conversation_id) orelse
            (if (positionals.items.len == 1) nonEmpty(positionals.items[0]) else null);
        if (resolved_conv == null or positionals.items.len > 1) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("conversation_id", resolved_conv.?);
        try obj.end();
        return .{ .socket = .agent, .capability = "bot_delete_conversation", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "channels")) {
        if (positionals.items.len > 1) return error.InvalidArguments;
        const resolved_bot = nonEmpty(bot_target) orelse
            (if (positionals.items.len == 1) nonEmpty(positionals.items[0]) else null);
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        if (resolved_bot) |v| try obj.fieldString("bot", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "bot_channels", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "bind-channel")) {
        if (positionals.items.len < 1 or positionals.items.len > 2) return error.InvalidArguments;
        const channel_id = nonEmpty(positionals.items[0]) orelse return error.InvalidArguments;
        const pos_bot = if (positionals.items.len == 2) nonEmpty(positionals.items[1]) else null;
        const resolved_bot = nonEmpty(bot_target) orelse pos_bot;
        if (unbind and resolved_bot != null) return error.InvalidArguments;
        if (!unbind and resolved_bot == null) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("channel_id", channel_id);
        if (unbind) {
            try obj.fieldBool("unbind", true);
        } else {
            try obj.fieldString("bot", resolved_bot.?);
        }
        try obj.end();
        return .{ .socket = .agent, .capability = "bot_bind_channel", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "schedules") or std.mem.eql(u8, sub, "crons")) {
        if (positionals.items.len > 1) return error.InvalidArguments;
        const resolved_bot = nonEmpty(bot_target) orelse
            (if (positionals.items.len == 1) nonEmpty(positionals.items[0]) else null);
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        if (resolved_bot) |v| try obj.fieldString("bot", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "bot_schedules", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "run-schedule") or std.mem.eql(u8, sub, "run-cron")) {
        if (positionals.items.len != 1) return error.InvalidArguments;
        const job_id = nonEmpty(positionals.items[0]) orelse return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("job_id", job_id);
        try obj.end();
        return .{ .socket = .agent, .capability = "bot_run_schedule", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "delete-schedule") or
        std.mem.eql(u8, sub, "rm-schedule") or
        std.mem.eql(u8, sub, "delete-cron"))
    {
        if (positionals.items.len != 1) return error.InvalidArguments;
        const job_id = nonEmpty(positionals.items[0]) orelse return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("job_id", job_id);
        try obj.end();
        return .{ .socket = .agent, .capability = "bot_delete_schedule", .params_json = out.written() };
    }

    return error.UnknownCommand;
}

fn isNegativeNumberToken(arg: []const u8) bool {
    if (arg.len < 2 or arg[0] != '-') return false;
    return std.ascii.isDigit(arg[1]);
}

fn buildConfigRequest(
    arena: Allocator,
    argv: []const []const u8,
) BuildError!BuiltRequest {
    if (argv.len == 0) return error.HelpRequested;
    const sub = argv[0];
    if (std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "help")) {
        return error.HelpRequested;
    }
    const rest = argv[1..];

    var category: ?[]const u8 = null;
    var query: ?[]const u8 = null;
    var positionals: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    var literal_rest = false;
    while (i < rest.len) : (i += 1) {
        const arg = rest[i];
        if (!literal_rest) {
            if (std.mem.eql(u8, arg, "--")) {
                literal_rest = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                return error.HelpRequested;
            }
            if (parseFlagValue(rest, &i, "--category", "-c")) |val| {
                category = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--query", "-q")) |val| {
                query = val;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "-") and !isNegativeNumberToken(arg)) {
                return error.InvalidArguments;
            }
        }
        try positionals.append(arena, arg);
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;

    if (std.mem.eql(u8, sub, "list") or std.mem.eql(u8, sub, "ls")) {
        if (positionals.items.len != 0) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        if (nonEmpty(category)) |v| try obj.fieldString("category", v);
        if (nonEmpty(query)) |v| try obj.fieldString("query", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "config_list", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "get")) {
        if (positionals.items.len != 1) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("key", positionals.items[0]);
        try obj.end();
        return .{ .socket = .agent, .capability = "config_get", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "set")) {
        if (positionals.items.len < 2) return error.InvalidArguments;
        const key = positionals.items[0];
        const value = try std.mem.join(arena, " ", positionals.items[1..]);
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("key", key);
        try obj.fieldString("value", value);
        try obj.end();
        return .{ .socket = .agent, .capability = "config_set", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "reset") or std.mem.eql(u8, sub, "unset")) {
        if (positionals.items.len != 1) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("key", positionals.items[0]);
        try obj.end();
        return .{ .socket = .agent, .capability = "config_reset", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "reload")) {
        if (positionals.items.len != 0) return error.InvalidArguments;
        return .{ .socket = .agent, .capability = "config_reload", .params_json = "{}" };
    }

    return error.UnknownCommand;
}

fn buildHooksRequest(
    arena: Allocator,
    argv: []const []const u8,
) BuildError!BuiltRequest {
    if (argv.len == 0) return error.HelpRequested;
    const sub = argv[0];
    if (std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "help")) {
        return error.HelpRequested;
    }
    const rest = argv[1..];

    var source: ?[]const u8 = null;
    var installed_only = false;
    var json_output = false;
    var positionals: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const arg = rest[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return error.HelpRequested;
        }
        if (parseFlagValue(rest, &i, "--source", "-s")) |val| {
            source = val;
            continue;
        }
        if (std.mem.eql(u8, arg, "--installed-only") or std.mem.eql(u8, arg, "--installed")) {
            installed_only = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--json")) {
            json_output = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) {
            return error.InvalidArguments;
        }
        try positionals.append(arena, arg);
    }

    if (positionals.items.len != 0) return error.InvalidArguments;

    if (std.mem.eql(u8, sub, "status") or std.mem.eql(u8, sub, "doctor")) {
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        if (nonEmpty(source)) |v| try obj.fieldString("source", v);
        if (installed_only) try obj.fieldBool("installed_only", true);
        try obj.end();
        return .{
            .socket = .agent,
            .capability = "hooks_status",
            .params_json = out.written(),
            .plain_text_field = if (json_output) null else "summary",
        };
    }

    if (std.mem.eql(u8, sub, "repair") or std.mem.eql(u8, sub, "setup")) {
        if (source != null or installed_only) return error.InvalidArguments;
        return .{
            .socket = .agent,
            .capability = "hooks_repair",
            .params_json = "{}",
            .plain_text_field = if (json_output) null else "summary",
        };
    }

    return error.UnknownCommand;
}

fn buildSubProjectRequest(
    arena: Allocator,
    argv: []const []const u8,
    env_surface: ?[]const u8,
    caller_cwd: ?[]const u8,
) BuildError!BuiltRequest {
    if (argv.len == 0) return error.HelpRequested;
    const sub = argv[0];
    if (std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "help")) {
        return error.HelpRequested;
    }
    const rest = argv[1..];

    var workspace: ?[]const u8 = null;
    var surface: ?[]const u8 = null;
    var alias_name: ?[]const u8 = null;
    var clear_name = false;
    var allow_missing = false;
    var positionals: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    var literal_rest = false;
    while (i < rest.len) : (i += 1) {
        const arg = rest[i];
        if (!literal_rest) {
            if (std.mem.eql(u8, arg, "--")) {
                literal_rest = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                return error.HelpRequested;
            }
            if (parseFlagValue(rest, &i, "--workspace", "-w")) |val| {
                workspace = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--surface", "-s")) |val| {
                surface = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--name", "-n")) |val| {
                alias_name = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--alias", null)) |val| {
                alias_name = val;
                continue;
            }
            if (std.mem.eql(u8, arg, "--clear")) {
                clear_name = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--allow-missing")) {
                allow_missing = true;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "-")) {
                return error.InvalidArguments;
            }
        }
        try positionals.append(arena, arg);
    }

    const resolved_surface = nonEmpty(surface) orelse nonEmpty(env_surface);

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;

    if (std.mem.eql(u8, sub, "list") or std.mem.eql(u8, sub, "ls")) {
        if (positionals.items.len != 0) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        if (nonEmpty(workspace)) |v| try obj.fieldString("workspace", v);
        if (resolved_surface) |v| try obj.fieldString("caller_surface_id", v);
        if (nonEmpty(caller_cwd)) |v| try obj.fieldString("caller_cwd", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "subproject_list", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "add")) {
        if (positionals.items.len != 1) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("path", positionals.items[0]);
        if (nonEmpty(alias_name)) |v| try obj.fieldString("name", v);
        if (allow_missing) try obj.fieldBool("allow_missing", true);
        if (nonEmpty(workspace)) |v| try obj.fieldString("workspace", v);
        if (resolved_surface) |v| try obj.fieldString("caller_surface_id", v);
        if (nonEmpty(caller_cwd)) |v| try obj.fieldString("caller_cwd", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "subproject_add", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "remove") or
        std.mem.eql(u8, sub, "rm") or
        std.mem.eql(u8, sub, "delete") or
        std.mem.eql(u8, sub, "del"))
    {
        if (positionals.items.len != 1) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("target", positionals.items[0]);
        if (nonEmpty(workspace)) |v| try obj.fieldString("workspace", v);
        if (resolved_surface) |v| try obj.fieldString("caller_surface_id", v);
        if (nonEmpty(caller_cwd)) |v| try obj.fieldString("caller_cwd", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "subproject_remove", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "rename")) {
        if (positionals.items.len == 0) return error.InvalidArguments;
        const target = positionals.items[0];
        const new_name: []const u8 = if (clear_name) blk: {
            if (positionals.items.len > 1 or alias_name != null) return error.InvalidArguments;
            break :blk "";
        } else if (alias_name) |v| blk: {
            if (positionals.items.len > 1) return error.InvalidArguments;
            break :blk v;
        } else blk: {
            if (positionals.items.len < 2) return error.InvalidArguments;
            break :blk try std.mem.join(arena, " ", positionals.items[1..]);
        };
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("target", target);
        try obj.fieldString("name", new_name);
        if (nonEmpty(workspace)) |v| try obj.fieldString("workspace", v);
        if (resolved_surface) |v| try obj.fieldString("caller_surface_id", v);
        if (nonEmpty(caller_cwd)) |v| try obj.fieldString("caller_cwd", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "subproject_rename", .params_json = out.written() };
    }

    return error.UnknownCommand;
}

fn buildWorktreeRequest(
    arena: Allocator,
    argv: []const []const u8,
    env_surface: ?[]const u8,
    caller_cwd: ?[]const u8,
) BuildError!BuiltRequest {
    if (argv.len == 0) return error.HelpRequested;
    const sub = argv[0];
    if (std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "help")) {
        return error.HelpRequested;
    }
    const rest = argv[1..];

    var repo: ?[]const u8 = null;
    var workspace: ?[]const u8 = null;
    var surface: ?[]const u8 = null;
    var branch: ?[]const u8 = null;
    var base_ref: ?[]const u8 = null;
    var dir_path: ?[]const u8 = null;
    var agent_id: ?[]const u8 = null;
    var model_id: ?[]const u8 = null;
    var mode: ?[]const u8 = null;
    var effort: ?[]const u8 = null;
    var task: ?[]const u8 = null;
    var open_tab = false;
    var new_tab = false;
    var run_setup = false;
    var force = false;
    var close_tabs = false;
    var delete_branch = false;
    var positionals: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    var literal_rest = false;
    while (i < rest.len) : (i += 1) {
        const arg = rest[i];
        if (!literal_rest) {
            if (std.mem.eql(u8, arg, "--")) {
                literal_rest = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                return error.HelpRequested;
            }
            if (parseFlagValue(rest, &i, "--repo", "-r")) |val| {
                repo = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--workspace", "-w")) |val| {
                workspace = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--surface", "-s")) |val| {
                surface = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--branch", "-b")) |val| {
                branch = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--base", null)) |val| {
                base_ref = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--path", "-p")) |val| {
                dir_path = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--agent", "-a")) |val| {
                agent_id = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--model", "-m")) |val| {
                model_id = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--mode", null)) |val| {
                mode = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--effort", null)) |val| {
                effort = val;
                continue;
            }
            if (parseFlagValue(rest, &i, "--task", "-t")) |val| {
                task = val;
                continue;
            }
            if (std.mem.eql(u8, arg, "--open")) {
                open_tab = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--new-tab")) {
                new_tab = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--run-setup")) {
                run_setup = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--force") or std.mem.eql(u8, arg, "-f")) {
                force = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--close-tabs")) {
                close_tabs = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--delete-branch")) {
                delete_branch = true;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "-")) {
                return error.InvalidArguments;
            }
        }
        try positionals.append(arena, arg);
    }

    const resolved_surface = nonEmpty(surface) orelse nonEmpty(env_surface);

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;

    if (std.mem.eql(u8, sub, "list") or std.mem.eql(u8, sub, "ls")) {
        if (positionals.items.len != 0) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        if (nonEmpty(repo)) |v| try obj.fieldString("repo", v);
        if (nonEmpty(workspace)) |v| try obj.fieldString("workspace", v);
        if (resolved_surface) |v| try obj.fieldString("caller_surface_id", v);
        if (nonEmpty(caller_cwd)) |v| try obj.fieldString("caller_cwd", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "worktree_list", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "create") or std.mem.eql(u8, sub, "add")) {
        const resolved_branch = nonEmpty(branch) orelse blk: {
            if (positionals.items.len != 1) return error.InvalidArguments;
            break :blk nonEmpty(positionals.items[0]);
        };
        if (resolved_branch == null) return error.InvalidArguments;
        if (branch != null and positionals.items.len > 0) return error.InvalidArguments;

        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("branch", resolved_branch.?);
        if (nonEmpty(base_ref)) |v| try obj.fieldString("base", v);
        if (nonEmpty(dir_path)) |v| try obj.fieldString("path", v);
        if (nonEmpty(repo)) |v| try obj.fieldString("repo", v);
        if (nonEmpty(workspace)) |v| try obj.fieldString("workspace", v);
        if (open_tab or nonEmpty(agent_id) != null) try obj.fieldBool("open", true);
        if (nonEmpty(agent_id)) |v| try obj.fieldString("agent_id", v);
        if (nonEmpty(model_id)) |v| try obj.fieldString("model_id", v);
        if (nonEmpty(mode)) |v| try obj.fieldString("mode", v);
        if (nonEmpty(effort)) |v| try obj.fieldString("reasoning_effort", v);
        if (nonEmpty(task)) |v| try obj.fieldString("task", v);
        if (run_setup) try obj.fieldBool("run_setup", true);
        if (resolved_surface) |v| try obj.fieldString("caller_surface_id", v);
        if (nonEmpty(caller_cwd)) |v| try obj.fieldString("caller_cwd", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "worktree_create", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "open")) {
        if (positionals.items.len != 1) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("target", positionals.items[0]);
        if (new_tab) try obj.fieldBool("new_tab", true);
        if (nonEmpty(agent_id)) |v| try obj.fieldString("agent_id", v);
        if (nonEmpty(model_id)) |v| try obj.fieldString("model_id", v);
        if (nonEmpty(mode)) |v| try obj.fieldString("mode", v);
        if (nonEmpty(effort)) |v| try obj.fieldString("reasoning_effort", v);
        if (nonEmpty(task)) |v| try obj.fieldString("task", v);
        if (run_setup) try obj.fieldBool("run_setup", true);
        if (nonEmpty(repo)) |v| try obj.fieldString("repo", v);
        if (nonEmpty(workspace)) |v| try obj.fieldString("workspace", v);
        if (resolved_surface) |v| try obj.fieldString("caller_surface_id", v);
        if (nonEmpty(caller_cwd)) |v| try obj.fieldString("caller_cwd", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "worktree_open", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "remove") or
        std.mem.eql(u8, sub, "rm") or
        std.mem.eql(u8, sub, "delete") or
        std.mem.eql(u8, sub, "del"))
    {
        if (positionals.items.len != 1) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        try obj.fieldString("target", positionals.items[0]);
        if (force) try obj.fieldBool("force", true);
        if (close_tabs) try obj.fieldBool("close_tabs", true);
        if (delete_branch) try obj.fieldBool("delete_branch", true);
        if (nonEmpty(repo)) |v| try obj.fieldString("repo", v);
        if (nonEmpty(workspace)) |v| try obj.fieldString("workspace", v);
        if (resolved_surface) |v| try obj.fieldString("caller_surface_id", v);
        if (nonEmpty(caller_cwd)) |v| try obj.fieldString("caller_cwd", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "worktree_remove", .params_json = out.written() };
    }

    if (std.mem.eql(u8, sub, "prune")) {
        if (positionals.items.len != 0) return error.InvalidArguments;
        var obj = JsonObjWriter.init(w);
        try obj.begin();
        if (nonEmpty(repo)) |v| try obj.fieldString("repo", v);
        if (nonEmpty(workspace)) |v| try obj.fieldString("workspace", v);
        if (resolved_surface) |v| try obj.fieldString("caller_surface_id", v);
        if (nonEmpty(caller_cwd)) |v| try obj.fieldString("caller_cwd", v);
        try obj.end();
        return .{ .socket = .agent, .capability = "worktree_prune", .params_json = out.written() };
    }

    return error.UnknownCommand;
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    if (value) |v| {
        if (v.len > 0) return v;
    }
    return null;
}

fn parseFlagValue(
    rest: []const []const u8,
    index: *usize,
    long_flag: []const u8,
    short_flag: ?[]const u8,
) ?[]const u8 {
    const arg = rest[index.*];
    if (std.mem.eql(u8, arg, long_flag) or (short_flag != null and std.mem.eql(u8, arg, short_flag.?))) {
        if (index.* + 1 >= rest.len) return null;
        index.* += 1;
        return rest[index.*];
    }
    if (arg.len > long_flag.len and
        std.mem.startsWith(u8, arg, long_flag) and
        arg[long_flag.len] == '=')
    {
        return arg[long_flag.len + 1 ..];
    }
    return null;
}

const JsonObjWriter = struct {
    w: *std.Io.Writer,
    first: bool = true,

    fn init(w: *std.Io.Writer) JsonObjWriter {
        return .{ .w = w };
    }

    fn begin(self: *JsonObjWriter) !void {
        try self.w.writeByte('{');
    }

    fn end(self: *JsonObjWriter) !void {
        try self.w.writeByte('}');
    }

    fn writeKey(self: *JsonObjWriter, key: []const u8) !void {
        if (!self.first) try self.w.writeByte(',');
        self.first = false;
        try writeJsonString(self.w, key);
        try self.w.writeByte(':');
    }

    fn fieldString(self: *JsonObjWriter, key: []const u8, value: []const u8) !void {
        try self.writeKey(key);
        try writeJsonString(self.w, value);
    }

    fn fieldBool(self: *JsonObjWriter, key: []const u8, value: bool) !void {
        try self.writeKey(key);
        try self.w.writeAll(if (value) "true" else "false");
    }

    fn fieldInt(self: *JsonObjWriter, key: []const u8, value: i64) !void {
        try self.writeKey(key);
        try self.w.print("{d}", .{value});
    }
};

fn encodeSurfaceOnly(arena: Allocator, sid: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"surface_id\":");
    try writeJsonString(w, sid);
    try w.writeByte('}');
    return out.written();
}

fn encodeWireRequest(arena: Allocator, name: []const u8, params_json: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"name\":");
    try writeJsonString(w, name);
    try w.writeAll(",\"params\":");
    try w.writeAll(params_json);
    try w.writeByte('}');
    return out.written();
}

fn sendRequest(arena: Allocator, path: []const u8, request: []const u8) ![]const u8 {
    const address = try std.Io.net.UnixAddress.init(path);
    const stream = try address.connect(global.io());
    defer stream.close(global.io());

    var writer = stream.writer(global.io(), &.{});
    try writer.interface.writeAll(request);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();

    var read_buf: [8192]u8 = undefined;
    var reader = stream.reader(global.io(), &read_buf);
    var response: std.Io.Writer.Allocating = .init(arena);
    while (true) {
        const chunk = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => {
                const rest = reader.interface.buffered();
                if (rest.len > 0) try response.writer.writeAll(rest);
                break;
            },
            error.StreamTooLong => {
                const buffered = reader.interface.buffered();
                if (response.written().len + buffered.len > max_response_bytes) {
                    return error.ResponseTooLarge;
                }
                try response.writer.writeAll(buffered);
                reader.interface.tossBuffered();
                continue;
            },
            else => return err,
        };
        if (response.written().len + chunk.len > max_response_bytes) {
            return error.ResponseTooLarge;
        }
        try response.writer.writeAll(chunk);
        break;
    }
    return std.mem.trim(u8, response.written(), " \t\r\n");
}

fn emitResponse(arena: Allocator, wire_response: []const u8, plain_text_field: ?[]const u8) !u8 {
    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(global.io(), &stdout_buf);
    const stdout = &stdout_writer.interface;

    const parsed = std.json.parseFromSlice(std.json.Value, arena, wire_response, .{}) catch {
        try stdout.writeAll(wire_response);
        try stdout.writeByte('\n');
        try stdout.flush();
        return 1;
    };
    if (parsed.value != .object) {
        try stdout.writeAll(wire_response);
        try stdout.writeByte('\n');
        try stdout.flush();
        return 1;
    }
    const obj = parsed.value.object;
    const is_ok = if (obj.get("ok")) |v| (v == .bool and v.bool) else false;
    if (!is_ok) {
        const err_msg = if (obj.get("error")) |e|
            (if (e == .string) e.string else "request failed")
        else
            "request failed";
        std.debug.print("adeck +ctl: {s}\n", .{err_msg});
        return 1;
    }

    if (obj.get("result")) |result_val| {
        if (plain_text_field) |field_name| {
            if (result_val == .object) {
                if (result_val.object.get(field_name)) |field_val| {
                    if (field_val == .string) {
                        try stdout.writeAll(field_val.string);
                        if (field_val.string.len == 0 or field_val.string[field_val.string.len - 1] != '\n') {
                            try stdout.writeByte('\n');
                        }
                        try stdout.flush();
                        return 0;
                    }
                }
            }
        }
        const json_out = try std.json.Stringify.valueAlloc(arena, result_val, .{});
        try stdout.writeAll(json_out);
        try stdout.writeByte('\n');
        try stdout.flush();

        // Surface restart/new-window/approval notices on stderr so scripts
        // still receive clean JSON on stdout while users see actionable reminders.
        if (result_val == .object) {
            if (result_val.object.get("notice")) |notice_val| {
                if (notice_val == .string and notice_val.string.len > 0) {
                    std.debug.print("adeck +ctl: {s}\n", .{notice_val.string});
                }
            } else if (result_val.object.get("restart_required")) |rr_val| {
                if (rr_val == .bool and rr_val.bool) {
                    std.debug.print("adeck +ctl: Restart Adeck for this setting change to take effect.\n", .{});
                }
            }
        }
        return 0;
    }

    try stdout.writeAll("{\"ok\":true}\n");
    try stdout.flush();
    return 0;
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

test "buildRequest defaults to env surface and maps terminal commands" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list_req = try buildRequest(arena, &.{"list"}, null);
    try testing.expectEqual(TargetSocket.terminal, list_req.socket);
    try testing.expectEqualStrings("list_terminals", list_req.capability);
    try testing.expectEqualStrings("{}", list_req.params_json);

    const tab_req = try buildRequest(arena, &.{"new-tab"}, "42");
    try testing.expectEqualStrings("new_tab", tab_req.capability);
    try testing.expectEqualStrings("{\"surface_id\":\"42\"}", tab_req.params_json);

    const split_req = try buildRequest(arena, &.{ "split", "--surface", "99", "--direction", "down" }, "42");
    try testing.expectEqualStrings("new_split", split_req.capability);
    try testing.expectEqualStrings("{\"surface_id\":\"99\",\"direction\":\"down\"}", split_req.params_json);

    const read_scroll = try buildRequest(arena, &.{ "read", "--offset", "10", "--rows", "25", "--plain" }, "7");
    try testing.expectEqualStrings("read_scrollback", read_scroll.capability);
    try testing.expectEqualStrings("{\"surface_id\":\"7\",\"offset\":10,\"rows\":25}", read_scroll.params_json);
    try testing.expectEqualStrings("text", read_scroll.plain_text_field.?);

    const run_req = try buildRequest(arena, &.{ "run", "git", "status" }, "7");
    try testing.expectEqualStrings("run_command", run_req.capability);
    try testing.expectEqualStrings("{\"surface_id\":\"7\",\"command\":\"git status\"}", run_req.params_json);

    const goto_req = try buildRequest(arena, &.{ "goto-tab", "3" }, "7");
    try testing.expectEqualStrings("goto_tab", goto_req.capability);
    try testing.expectEqualStrings("{\"surface_id\":\"7\",\"index\":3}", goto_req.params_json);

    try testing.expectError(error.MissingSurface, buildRequest(arena, &.{"new-tab"}, null));
    try testing.expectError(error.UnknownCommand, buildRequest(arena, &.{"bogus"}, "7"));
}

test "buildRequest maps agent and daemon commands to agent socket" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const agent_list = try buildRequest(arena, &.{ "agent", "list", "--status", "idle" }, "123");
    try testing.expectEqual(TargetSocket.agent, agent_list.socket);
    try testing.expectEqualStrings("agent_list", agent_list.capability);
    try testing.expectEqualStrings("{\"status\":\"idle\",\"caller_surface_id\":\"123\"}", agent_list.params_json);

    const agent_send = try buildRequest(arena, &.{ "agent", "send", "sess-1", "--wait", "--timeout", "90", "please", "review" }, "123");
    try testing.expectEqual(TargetSocket.agent, agent_send.socket);
    try testing.expectEqualStrings("agent_send", agent_send.capability);
    try testing.expectEqualStrings(
        "{\"target\":\"sess-1\",\"message\":\"please review\",\"wait\":true,\"timeout_ms\":90000,\"caller_surface_id\":\"123\"}",
        agent_send.params_json,
    );

    const agent_launch = try buildRequest(arena, &.{ "agent", "launch", "--agent", "claude", "--cwd", "/tmp/repo", "--task", "run tests" }, "123");
    try testing.expectEqual(TargetSocket.agent, agent_launch.socket);
    try testing.expectEqualStrings("agent_launch", agent_launch.capability);
    try testing.expectEqualStrings(
        "{\"agent_id\":\"claude\",\"cwd\":\"/tmp/repo\",\"task\":\"run tests\",\"caller_surface_id\":\"123\"}",
        agent_launch.params_json,
    );

    const dm_status = try buildRequest(arena, &.{ "daemon", "status" }, "123");
    try testing.expectEqual(TargetSocket.agent, dm_status.socket);
    try testing.expectEqualStrings("daemon_status", dm_status.capability);

    const dm_bots = try buildRequest(arena, &.{ "daemon", "bots" }, "123");
    try testing.expectEqual(TargetSocket.agent, dm_bots.socket);
    try testing.expectEqualStrings("daemon_bots", dm_bots.capability);
    try testing.expectEqualStrings("{}", dm_bots.params_json);

    const dm_list_bot = try buildRequest(arena, &.{ "daemon", "list", "--bot", "coder", "--limit", "5" }, "123");
    try testing.expectEqual(TargetSocket.agent, dm_list_bot.socket);
    try testing.expectEqualStrings("daemon_list", dm_list_bot.capability);
    try testing.expectEqualStrings("{\"bot\":\"coder\",\"limit\":5}", dm_list_bot.params_json);

    const dm_send_bot = try buildRequest(arena, &.{ "daemon", "send", "--bot", "@coder", "--wait", "review", "diff" }, "123");
    try testing.expectEqual(TargetSocket.agent, dm_send_bot.socket);
    try testing.expectEqualStrings("daemon_send", dm_send_bot.capability);
    try testing.expectEqualStrings(
        "{\"message\":\"review diff\",\"bot\":\"@coder\",\"wait\":true,\"caller_surface_id\":\"123\"}",
        dm_send_bot.params_json,
    );

    const dm_send = try buildRequest(arena, &.{ "daemon", "send", "--new", "--wait", "fix", "lint" }, "123");
    try testing.expectEqual(TargetSocket.agent, dm_send.socket);
    try testing.expectEqualStrings("daemon_send", dm_send.capability);
    try testing.expectEqualStrings(
        "{\"message\":\"fix lint\",\"new_conversation\":true,\"wait\":true,\"caller_surface_id\":\"123\"}",
        dm_send.params_json,
    );
}

test "buildRequest maps config and settings commands to agent socket" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list_req = try buildRequest(arena, &.{ "config", "list", "--category", "general", "--query", "lang" }, null);
    try testing.expectEqual(TargetSocket.agent, list_req.socket);
    try testing.expectEqualStrings("config_list", list_req.capability);
    try testing.expectEqualStrings("{\"category\":\"general\",\"query\":\"lang\"}", list_req.params_json);

    const get_req = try buildRequest(arena, &.{ "settings", "get", "terminal.theme" }, null);
    try testing.expectEqual(TargetSocket.agent, get_req.socket);
    try testing.expectEqualStrings("config_get", get_req.capability);
    try testing.expectEqualStrings("{\"key\":\"terminal.theme\"}", get_req.params_json);

    const set_req = try buildRequest(arena, &.{ "config", "set", "terminal.theme", "Catppuccin", "Mocha" }, null);
    try testing.expectEqual(TargetSocket.agent, set_req.socket);
    try testing.expectEqualStrings("config_set", set_req.capability);
    try testing.expectEqualStrings("{\"key\":\"terminal.theme\",\"value\":\"Catppuccin Mocha\"}", set_req.params_json);

    const neg_set_req = try buildRequest(arena, &.{ "config", "set", "performance.memory-reclamation-mb", "-1" }, null);
    try testing.expectEqual(TargetSocket.agent, neg_set_req.socket);
    try testing.expectEqualStrings("config_set", neg_set_req.capability);
    try testing.expectEqualStrings("{\"key\":\"performance.memory-reclamation-mb\",\"value\":\"-1\"}", neg_set_req.params_json);

    const reset_req = try buildRequest(arena, &.{ "config", "reset", "general.language" }, null);
    try testing.expectEqual(TargetSocket.agent, reset_req.socket);
    try testing.expectEqualStrings("config_reset", reset_req.capability);
    try testing.expectEqualStrings("{\"key\":\"general.language\"}", reset_req.params_json);

    const reload_req = try buildRequest(arena, &.{ "config", "reload" }, null);
    try testing.expectEqual(TargetSocket.agent, reload_req.socket);
    try testing.expectEqualStrings("config_reload", reload_req.capability);
    try testing.expectEqualStrings("{}", reload_req.params_json);

    try testing.expectError(error.InvalidArguments, buildRequest(arena, &.{ "config", "set", "terminal.theme" }, null));
    try testing.expectError(error.UnknownCommand, buildRequest(arena, &.{ "config", "bogus" }, null));
}

test "buildRequest maps subproject commands to agent socket" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list_req = try buildRequestWithCwd(arena, &.{ "subproject", "list" }, "42", "/tmp/ws");
    try testing.expectEqual(TargetSocket.agent, list_req.socket);
    try testing.expectEqualStrings("subproject_list", list_req.capability);
    try testing.expectEqualStrings("{\"caller_surface_id\":\"42\",\"caller_cwd\":\"/tmp/ws\"}", list_req.params_json);

    const add_req = try buildRequestWithCwd(
        arena,
        &.{ "sub-project", "add", "repos/iOS", "--name", "iOS App", "--workspace", "/tmp/ws" },
        null,
        null,
    );
    try testing.expectEqual(TargetSocket.agent, add_req.socket);
    try testing.expectEqualStrings("subproject_add", add_req.capability);
    try testing.expectEqualStrings(
        "{\"path\":\"repos/iOS\",\"name\":\"iOS App\",\"workspace\":\"/tmp/ws\"}",
        add_req.params_json,
    );

    const rm_req = try buildRequestWithCwd(arena, &.{ "subprojects", "rm", "iOS App" }, "42", null);
    try testing.expectEqual(TargetSocket.agent, rm_req.socket);
    try testing.expectEqualStrings("subproject_remove", rm_req.capability);
    try testing.expectEqualStrings("{\"target\":\"iOS App\",\"caller_surface_id\":\"42\"}", rm_req.params_json);

    const rename_req = try buildRequestWithCwd(arena, &.{ "subproject", "rename", "repos/iOS", "Mobile", "iOS" }, null, "/tmp/ws");
    try testing.expectEqual(TargetSocket.agent, rename_req.socket);
    try testing.expectEqualStrings("subproject_rename", rename_req.capability);
    try testing.expectEqualStrings(
        "{\"target\":\"repos/iOS\",\"name\":\"Mobile iOS\",\"caller_cwd\":\"/tmp/ws\"}",
        rename_req.params_json,
    );

    const clear_req = try buildRequestWithCwd(arena, &.{ "subproject", "rename", "repos/iOS", "--clear" }, null, "/tmp/ws");
    try testing.expectEqualStrings("subproject_rename", clear_req.capability);
    try testing.expectEqualStrings(
        "{\"target\":\"repos/iOS\",\"name\":\"\",\"caller_cwd\":\"/tmp/ws\"}",
        clear_req.params_json,
    );

    try testing.expectError(error.InvalidArguments, buildRequest(arena, &.{ "subproject", "add" }, null));
    try testing.expectError(error.InvalidArguments, buildRequest(arena, &.{ "subproject", "rename", "repos/iOS" }, null));
    try testing.expectError(error.UnknownCommand, buildRequest(arena, &.{ "subproject", "bogus" }, null));
}

test "buildRequest maps hooks status and repair commands to agent socket" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const status_req = try buildRequest(arena, &.{ "hooks", "status" }, null);
    try testing.expectEqual(TargetSocket.agent, status_req.socket);
    try testing.expectEqualStrings("hooks_status", status_req.capability);
    try testing.expectEqualStrings("{}", status_req.params_json);
    try testing.expectEqualStrings("summary", status_req.plain_text_field.?);

    const status_json = try buildRequest(arena, &.{ "hooks", "status", "--source", "claude", "--installed-only", "--json" }, null);
    try testing.expectEqual(TargetSocket.agent, status_json.socket);
    try testing.expectEqualStrings("hooks_status", status_json.capability);
    try testing.expectEqualStrings("{\"source\":\"claude\",\"installed_only\":true}", status_json.params_json);
    try testing.expect(status_json.plain_text_field == null);

    const repair_req = try buildRequest(arena, &.{ "hook", "repair" }, null);
    try testing.expectEqual(TargetSocket.agent, repair_req.socket);
    try testing.expectEqualStrings("hooks_repair", repair_req.capability);
    try testing.expectEqualStrings("{}", repair_req.params_json);
    try testing.expectEqualStrings("summary", repair_req.plain_text_field.?);

    try testing.expectError(error.InvalidArguments, buildRequest(arena, &.{ "hooks", "repair", "--source", "claude" }, null));
    try testing.expectError(error.UnknownCommand, buildRequest(arena, &.{ "hooks", "bogus" }, null));
}

test "buildRequest maps bot management and execution commands to agent socket" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list_req = try buildRequest(arena, &.{ "bot", "list", "--all" }, null);
    try testing.expectEqual(TargetSocket.agent, list_req.socket);
    try testing.expectEqualStrings("bot_list", list_req.capability);
    try testing.expectEqualStrings("{\"include_disabled\":true}", list_req.params_json);

    const show_req = try buildRequest(arena, &.{ "bots", "show", "@tester" }, null);
    try testing.expectEqualStrings("bot_show", show_req.capability);
    try testing.expectEqualStrings("{\"bot\":\"@tester\"}", show_req.params_json);

    const create_req = try buildRequestWithCwd(
        arena,
        &.{
            "bot",
            "create",
            "tester",
            "--title",
            "Tester",
            "--desc",
            "Runs tests",
            "--prompt-file",
            "prompts/tester.md",
            "--soul",
            "Thorough",
            "--executor",
            "claude",
            "--model",
            "opus",
            "--effort",
            "high",
            "--permission-mode",
            "fullAccess",
            "--workspace",
            "/tmp/repo",
        },
        null,
        "/tmp/ws",
    );
    try testing.expectEqualStrings("bot_create", create_req.capability);
    try testing.expectEqualStrings(
        "{\"name\":\"tester\",\"title\":\"Tester\",\"description\":\"Runs tests\",\"system_prompt_file\":\"prompts/tester.md\",\"soul\":\"Thorough\",\"default_executor\":\"claude\",\"default_model\":\"opus\",\"default_reasoning_effort\":\"high\",\"default_permission_mode\":\"fullAccess\",\"default_workspace\":\"/tmp/repo\",\"caller_cwd\":\"/tmp/ws\"}",
        create_req.params_json,
    );

    const update_req = try buildRequest(
        arena,
        &.{ "bot", "update", "tester", "--title", "QA Tester", "--clear-model", "--disable" },
        null,
    );
    try testing.expectEqualStrings("bot_update", update_req.capability);
    try testing.expectEqualStrings(
        "{\"bot\":\"tester\",\"title\":\"QA Tester\",\"default_model\":\"\",\"enabled\":false}",
        update_req.params_json,
    );

    const delete_req = try buildRequest(arena, &.{ "bot", "rm", "tester" }, null);
    try testing.expectEqualStrings("bot_delete", delete_req.capability);
    try testing.expectEqualStrings("{\"bot\":\"tester\"}", delete_req.params_json);

    const send_req = try buildRequest(arena, &.{ "bot", "send", "@tester", "--wait", "run", "fast", "tests" }, "42");
    try testing.expectEqualStrings("daemon_send", send_req.capability);
    try testing.expectEqualStrings(
        "{\"message\":\"run fast tests\",\"bot\":\"@tester\",\"wait\":true,\"caller_surface_id\":\"42\"}",
        send_req.params_json,
    );

    const convs_req = try buildRequest(arena, &.{ "bot", "conversations", "tester", "--limit", "10" }, null);
    try testing.expectEqualStrings("daemon_list", convs_req.capability);
    try testing.expectEqualStrings("{\"bot\":\"tester\",\"limit\":10}", convs_req.params_json);

    const rename_req = try buildRequest(arena, &.{ "bot", "rename-conversation", "conv-1", "Nightly", "QA" }, null);
    try testing.expectEqualStrings("bot_rename_conversation", rename_req.capability);
    try testing.expectEqualStrings("{\"conversation_id\":\"conv-1\",\"title\":\"Nightly QA\"}", rename_req.params_json);

    const del_conv_req = try buildRequest(arena, &.{ "bot", "delete-conversation", "conv-1" }, null);
    try testing.expectEqualStrings("bot_delete_conversation", del_conv_req.capability);
    try testing.expectEqualStrings("{\"conversation_id\":\"conv-1\"}", del_conv_req.params_json);

    const bind_req = try buildRequest(arena, &.{ "bot", "bind-channel", "ch-1", "@tester" }, null);
    try testing.expectEqualStrings("bot_bind_channel", bind_req.capability);
    try testing.expectEqualStrings("{\"channel_id\":\"ch-1\",\"bot\":\"@tester\"}", bind_req.params_json);

    const unbind_req = try buildRequest(arena, &.{ "bot", "bind-channel", "ch-1", "--unbind" }, null);
    try testing.expectEqualStrings("bot_bind_channel", unbind_req.capability);
    try testing.expectEqualStrings("{\"channel_id\":\"ch-1\",\"unbind\":true}", unbind_req.params_json);

    const sched_req = try buildRequest(arena, &.{ "bot", "schedules", "tester" }, null);
    try testing.expectEqualStrings("bot_schedules", sched_req.capability);
    try testing.expectEqualStrings("{\"bot\":\"tester\"}", sched_req.params_json);

    const run_sched_req = try buildRequest(arena, &.{ "bot", "run-schedule", "job-1" }, null);
    try testing.expectEqualStrings("bot_run_schedule", run_sched_req.capability);
    try testing.expectEqualStrings("{\"job_id\":\"job-1\"}", run_sched_req.params_json);

    const del_sched_req = try buildRequest(arena, &.{ "bot", "delete-schedule", "job-1" }, null);
    try testing.expectEqualStrings("bot_delete_schedule", del_sched_req.capability);
    try testing.expectEqualStrings("{\"job_id\":\"job-1\"}", del_sched_req.params_json);

    try testing.expectError(error.InvalidArguments, buildRequest(arena, &.{ "bot", "create" }, null));
    try testing.expectError(error.InvalidArguments, buildRequest(arena, &.{ "bot", "send", "@tester" }, null));
    try testing.expectError(error.InvalidArguments, buildRequest(arena, &.{ "bot", "update", "tester", "--enable", "--disable" }, null));
    try testing.expectError(error.InvalidArguments, buildRequest(arena, &.{ "bot", "bind-channel", "ch-1", "tester", "--unbind" }, null));
    try testing.expectError(error.UnknownCommand, buildRequest(arena, &.{ "bot", "bogus" }, null));
}

test "buildRequest maps worktree commands to agent socket" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list_req = try buildRequestWithCwd(arena, &.{ "worktree", "list", "--repo", "Cloud" }, "42", "/tmp/ws");
    try testing.expectEqual(TargetSocket.agent, list_req.socket);
    try testing.expectEqualStrings("worktree_list", list_req.capability);
    try testing.expectEqualStrings(
        "{\"repo\":\"Cloud\",\"caller_surface_id\":\"42\",\"caller_cwd\":\"/tmp/ws\"}",
        list_req.params_json,
    );

    const create_req = try buildRequestWithCwd(
        arena,
        &.{ "wt", "create", "feat/parallel-a", "--base", "main", "--agent", "claude", "--task", "Fix SSH", "--run-setup" },
        "7",
        "/tmp/repo",
    );
    try testing.expectEqual(TargetSocket.agent, create_req.socket);
    try testing.expectEqualStrings("worktree_create", create_req.capability);
    try testing.expectEqualStrings(
        "{\"branch\":\"feat/parallel-a\",\"base\":\"main\",\"open\":true,\"agent_id\":\"claude\",\"task\":\"Fix SSH\",\"run_setup\":true,\"caller_surface_id\":\"7\",\"caller_cwd\":\"/tmp/repo\"}",
        create_req.params_json,
    );

    const open_req = try buildRequestWithCwd(arena, &.{ "worktrees", "open", "feat/parallel-a", "--new-tab" }, null, "/tmp/repo");
    try testing.expectEqualStrings("worktree_open", open_req.capability);
    try testing.expectEqualStrings("{\"target\":\"feat/parallel-a\",\"new_tab\":true,\"caller_cwd\":\"/tmp/repo\"}", open_req.params_json);

    const rm_req = try buildRequestWithCwd(arena, &.{ "worktree", "rm", "feat/parallel-a", "--close-tabs", "--delete-branch" }, null, "/tmp/repo");
    try testing.expectEqualStrings("worktree_remove", rm_req.capability);
    try testing.expectEqualStrings(
        "{\"target\":\"feat/parallel-a\",\"close_tabs\":true,\"delete_branch\":true,\"caller_cwd\":\"/tmp/repo\"}",
        rm_req.params_json,
    );

    const prune_req = try buildRequestWithCwd(arena, &.{ "wt", "prune" }, null, "/tmp/repo");
    try testing.expectEqualStrings("worktree_prune", prune_req.capability);
    try testing.expectEqualStrings("{\"caller_cwd\":\"/tmp/repo\"}", prune_req.params_json);

    try testing.expectError(error.InvalidArguments, buildRequest(arena, &.{ "worktree", "create" }, null));
    try testing.expectError(error.InvalidArguments, buildRequest(arena, &.{ "worktree", "open" }, null));
    try testing.expectError(error.InvalidArguments, buildRequest(arena, &.{ "worktree", "remove" }, null));
    try testing.expectError(error.UnknownCommand, buildRequest(arena, &.{ "worktree", "bogus" }, null));
}
