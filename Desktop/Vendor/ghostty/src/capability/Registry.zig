//! The capability registry: the single, declarative source of truth for the
//! terminal's "open capability" surface. Each capability is one thing an AI
//! agent can ask the terminal to do (list terminals, read a screen, type text,
//! run a command, manage windows/tabs/splits, ...).
//!
//! This module is intentionally PURE: it holds no app state and performs no
//! I/O. It only describes the capabilities (their names, human/LLM-facing
//! descriptions, JSON Schemas, and whether they are "risky" and therefore
//! require an in-app approval prompt). The actual execution lives in
//! `App.dispatchCapability`, and the two are kept in sync by name.
//!
//! Keeping classification (`isRisky`) here — separate from execution — is what
//! lets the HTTP/server thread decide whether to gate a call on human approval
//! *before* it hands the work to the single app-thread dispatcher, without ever
//! touching app state off-thread.

const std = @import("std");

/// A single capability description. All fields are comptime string literals so
/// the whole table lives in the binary with no allocation.
pub const Capability = struct {
    /// The capability name (e.g. "run_command"). Stable public API.
    name: []const u8,

    /// Whether invoking this capability can meaningfully change state in a way
    /// the user would want to confirm first (running a command, closing a
    /// terminal). Risky capabilities are gated behind an in-app approval
    /// prompt; safe ones execute immediately.
    risky: bool,

    /// A one-line, human/LLM-facing description of this capability.
    description: []const u8,

    /// The JSON Schema for this capability's arguments. Must be a valid JSON object literal.
    input_schema: []const u8,
};

pub const Risk = enum { safe, agent_scoped, local_approval };

/// A JSON Schema shared by every capability that only needs a target surface.
const schema_surface_only =
    \\{"type":"object","properties":{"surface_id":{"type":"string","description":"The terminal surface id from list_terminals."}},"required":["surface_id"]}
;

/// The complete capability set. Add new capabilities here AND handle them in
/// `App.dispatchCapability` (they are matched by `name`).
pub const all = [_]Capability{
    .{
        .name = "list_terminals",
        .risky = false,
        .description = "List all open terminal surfaces with their id, title, working directory, and size.",
        .input_schema =
        \\{"type":"object","properties":{},"additionalProperties":false}
        ,
    },
    .{
        .name = "read_screen",
        .risky = false,
        .description = "Read the full contents (scrollback + visible screen) of a terminal as plain text and styled HTML.",
        .input_schema = schema_surface_only,
    },
    .{
        .name = "read_scrollback",
        .risky = false,
        .description = "Read a window of a terminal's scrollback history (plain text + HTML) starting at an absolute row offset.",
        .input_schema =
        \\{"type":"object","properties":{"surface_id":{"type":"string","description":"The terminal surface id."},"offset":{"type":"integer","minimum":0,"description":"Absolute row to start at (0 = oldest)."},"rows":{"type":"integer","minimum":1,"description":"Number of rows to read (default 40)."}},"required":["surface_id"]}
        ,
    },
    .{
        .name = "get_terminal_details",
        .risky = false,
        .description = "Get metadata about a terminal: title, working directory, foreground process id, and tty device.",
        .input_schema = schema_surface_only,
    },
    .{
        .name = "send_text",
        .risky = false,
        .description = "Type text into a terminal as if pasted. Does NOT press Enter, so the user can review before running. Use run_command to also submit.",
        .input_schema =
        \\{"type":"object","properties":{"surface_id":{"type":"string","description":"The terminal surface id."},"text":{"type":"string","description":"The text to type into the terminal."}},"required":["surface_id","text"]}
        ,
    },
    .{
        .name = "send_agent_message",
        .risky = true,
        .description = "Send a message to the currently running terminal agent and submit it, only if the expected foreground process still owns the terminal.",
        .input_schema =
        \\{"type":"object","properties":{"surface_id":{"type":"string"},"expected_foreground_pid":{"type":"integer","minimum":1},"text":{"type":"string"}},"required":["surface_id","expected_foreground_pid","text"]}
        ,
    },
    .{
        .name = "paste_agent_message",
        .risky = true,
        .description = "Paste a message into the currently running terminal agent without submitting it, only if the expected foreground process still owns the terminal.",
        .input_schema =
        \\{"type":"object","properties":{"surface_id":{"type":"string"},"expected_foreground_pid":{"type":"integer","minimum":1},"text":{"type":"string"}},"required":["surface_id","expected_foreground_pid","text"]}
        ,
    },
    .{
        .name = "submit_agent_message",
        .risky = true,
        .description = "Submit the current message in the running terminal agent, only if the expected foreground process still owns the terminal.",
        .input_schema =
        \\{"type":"object","properties":{"surface_id":{"type":"string"},"expected_foreground_pid":{"type":"integer","minimum":1}},"required":["surface_id","expected_foreground_pid"]}
        ,
    },
    .{
        .name = "interrupt_agent",
        .risky = true,
        .description = "Send Escape to interrupt a terminal agent's active turn without exiting the CLI, only if the expected foreground process still owns the terminal.",
        .input_schema =
        \\{"type":"object","properties":{"surface_id":{"type":"string"},"expected_foreground_pid":{"type":"integer","minimum":1}},"required":["surface_id","expected_foreground_pid"]}
        ,
    },
    .{
        .name = "read_agent_screen",
        .risky = true,
        .description = "Read the visible screen text of a terminal agent only if the expected foreground process still owns the terminal. Used to detect launch blockers (workspace-trust, login, or menu prompts) before any input is delivered.",
        .input_schema =
        \\{"type":"object","properties":{"surface_id":{"type":"string"},"expected_foreground_pid":{"type":"integer","minimum":1}},"required":["surface_id","expected_foreground_pid"]}
        ,
    },
    .{
        .name = "send_agent_keys",
        .risky = true,
        .description = "Write raw key bytes (for example a single menu key or carriage return) to a terminal agent without paste framing, only if the expected foreground process still owns the terminal. Used to answer recognized launch prompts; never used for message text.",
        .input_schema =
        \\{"type":"object","properties":{"surface_id":{"type":"string"},"expected_foreground_pid":{"type":"integer","minimum":1},"text":{"type":"string"}},"required":["surface_id","expected_foreground_pid","text"]}
        ,
    },
    .{
        .name = "focus_terminal",
        .risky = false,
        .description = "Bring a terminal to the foreground (raise its window and select its tab/split).",
        .input_schema = schema_surface_only,
    },
    .{
        .name = "new_window",
        .risky = false,
        .description = "Open a new terminal window. Optionally inherits from an existing surface for font/directory context.",
        .input_schema =
        \\{"type":"object","properties":{"surface_id":{"type":"string","description":"Optional existing surface id to inherit context from."}},"additionalProperties":false}
        ,
    },
    .{
        .name = "new_tab",
        .risky = false,
        .description = "Open a new tab in the same window as the given terminal.",
        .input_schema = schema_surface_only,
    },
    .{
        .name = "new_split",
        .risky = false,
        .description = "Split a terminal, creating a new terminal alongside it.",
        .input_schema =
        \\{"type":"object","properties":{"surface_id":{"type":"string","description":"The terminal surface id to split."},"direction":{"type":"string","enum":["right","down","left","up"],"description":"Where to place the new split (default right)."}},"required":["surface_id"]}
        ,
    },
    .{
        .name = "goto_tab",
        .risky = false,
        .description = "Jump to a specific tab (1-based index) in the window containing the given terminal.",
        .input_schema =
        \\{"type":"object","properties":{"surface_id":{"type":"string","description":"A terminal surface id in the target window."},"index":{"type":"integer","minimum":1,"description":"1-based tab index."}},"required":["surface_id","index"]}
        ,
    },
    .{
        .name = "run_command",
        .risky = true,
        .description = "Type a command into a terminal and press Enter to run it. Requires the user to approve in-app before it executes.",
        .input_schema =
        \\{"type":"object","properties":{"surface_id":{"type":"string","description":"The terminal surface id."},"command":{"type":"string","description":"The command to run (Enter is appended automatically)."}},"required":["surface_id","command"]}
        ,
    },
    .{
        .name = "close_terminal",
        .risky = true,
        .description = "Close a terminal surface. Requires the user to approve in-app before it executes.",
        .input_schema = schema_surface_only,
    },
};

/// Find a capability by name, or null if it isn't a known capability.
pub fn find(name: []const u8) ?Capability {
    for (all) |cap| {
        if (std.mem.eql(u8, cap.name, name)) return cap;
    }
    return null;
}

/// Whether a capability requires an in-app approval prompt before it runs.
/// Unknown names are treated as risky (fail safe): the dispatcher rejects them
/// anyway, but classifying an unknown as risky avoids ever running something
/// unrecognized without a prompt.
pub fn isRisky(name: []const u8) bool {
    return if (find(name)) |cap| cap.risky else true;
}

pub fn risk(name: []const u8) Risk {
    if (std.mem.eql(u8, name, "send_agent_message") or
        std.mem.eql(u8, name, "paste_agent_message") or
        std.mem.eql(u8, name, "submit_agent_message") or
        std.mem.eql(u8, name, "interrupt_agent") or
        std.mem.eql(u8, name, "read_agent_screen") or
        std.mem.eql(u8, name, "send_agent_keys")) return .agent_scoped;
    return if (isRisky(name)) .local_approval else .safe;
}

pub fn foregroundProcessMatches(expected: i64, actual: ?u64) bool {
    return expected > 0 and actual != null and actual.? == @as(u64, @intCast(expected));
}

test "every capability has a unique, non-empty name and valid schema" {
    const testing = std.testing;
    for (all, 0..) |cap, i| {
        try testing.expect(cap.name.len > 0);
        try testing.expect(cap.description.len > 0);

        // input_schema must parse as JSON.
        var parsed = try std.json.parseFromSlice(
            std.json.Value,
            testing.allocator,
            cap.input_schema,
            .{},
        );
        defer parsed.deinit();
        try testing.expect(parsed.value == .object);

        // Names must be unique.
        for (all[i + 1 ..]) |other| {
            try testing.expect(!std.mem.eql(u8, cap.name, other.name));
        }
    }
}

test "find and isRisky" {
    const testing = std.testing;
    try testing.expect(find("list_terminals") != null);
    try testing.expect(find("does_not_exist") == null);

    try testing.expect(!isRisky("list_terminals"));
    try testing.expect(!isRisky("send_text"));
    try testing.expect(isRisky("run_command"));
    try testing.expect(isRisky("close_terminal"));
    try testing.expectEqual(Risk.agent_scoped, risk("send_agent_message"));
    try testing.expectEqual(Risk.agent_scoped, risk("paste_agent_message"));
    try testing.expectEqual(Risk.agent_scoped, risk("submit_agent_message"));
    try testing.expectEqual(Risk.agent_scoped, risk("interrupt_agent"));
    try testing.expectEqual(Risk.agent_scoped, risk("read_agent_screen"));
    try testing.expectEqual(Risk.agent_scoped, risk("send_agent_keys"));
    try testing.expectEqual(Risk.local_approval, risk("run_command"));
    try testing.expect(foregroundProcessMatches(42, 42));
    try testing.expect(!foregroundProcessMatches(42, 43));
    try testing.expect(!foregroundProcessMatches(42, null));
    // Unknown capabilities fail safe (treated as risky).
    try testing.expect(isRisky("unknown"));
}
