//! Local, non-network IPC for the Agent Control CLI (`adeck +ctl`).

const std = @import("std");
const builtin = @import("builtin");
const global = @import("global.zig");

pub const Server = @import("agentipc/Server.zig");

/// Per-user Unix-domain socket used by the running app (Zig terminal core)
/// and `adeck +ctl` for terminal surface capabilities.
/// Honors `ADECK_CTL_SOCKET_PATH` when set so Debug and Release instances
/// running side-by-side stay strictly isolated.
pub fn socketPath(buf: []u8) ?[]const u8 {
    return resolveSocketPath(buf, "ADECK_CTL_SOCKET_PATH", "ctl.sock");
}

/// Per-user Unix-domain socket used by the macOS app host (`AgentControlServer`)
/// and `adeck +ctl agent|daemon` for Agent and AdeckDaemon control.
/// Honors `ADECK_AGENT_SOCKET_PATH` when set so Debug and Release instances
/// running side-by-side stay strictly isolated.
pub fn agentSocketPath(buf: []u8) ?[]const u8 {
    return resolveSocketPath(buf, "ADECK_AGENT_SOCKET_PATH", "agent.sock");
}

fn resolveSocketPath(buf: []u8, env_key: []const u8, suffix: []const u8) ?[]const u8 {
    const override = global.environ().getAlloc(global.alloc(), env_key) catch null;
    defer if (override) |value| global.alloc().free(value);
    if (override) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) {
            return std.mem.print(buf, "{s}", .{trimmed}) catch null;
        }
    }

    const allocated = global.environ().getAlloc(global.alloc(), "TMPDIR") catch null;
    defer if (allocated) |value| global.alloc().free(value);
    const dir = allocated orelse "/tmp";
    return formatDefaultSocketPath(buf, dir, std.c.getuid(), builtin.mode == .debug, suffix);
}

fn formatDefaultSocketPath(
    buf: []u8,
    tmp_dir: []const u8,
    uid: std.c.uid_t,
    is_debug: bool,
    suffix: []const u8,
) ?[]const u8 {
    const debug_tag: []const u8 = if (is_debug) "-debug" else "";
    return std.mem.print(buf, "{s}/adeck-{d}{s}.{s}", .{
        std.mem.trimEnd(u8, tmp_dir, "/"),
        uid,
        debug_tag,
        suffix,
    }) catch null;
}

test "formatDefaultSocketPath isolates Debug and Release socket names" {
    const testing = std.testing;
    var buf: [256]u8 = undefined;

    const release_ctl = formatDefaultSocketPath(&buf, "/tmp/", 501, false, "ctl.sock").?;
    try testing.expectEqualStrings("/tmp/adeck-501.ctl.sock", release_ctl);

    const debug_ctl = formatDefaultSocketPath(&buf, "/tmp/", 501, true, "ctl.sock").?;
    try testing.expectEqualStrings("/tmp/adeck-501-debug.ctl.sock", debug_ctl);

    const debug_agent = formatDefaultSocketPath(&buf, "/var/folders/xx/", 501, true, "agent.sock").?;
    try testing.expectEqualStrings("/var/folders/xx/adeck-501-debug.agent.sock", debug_agent);
}

test {
    std.testing.refAllDecls(@This());
}
