//! Agent event classifier.
//!
//! This terminal treats desktop notifications emitted by terminal AI agents
//! (Claude Code, Codex, Cursor, ...) as semantic "agent events" so that the
//! application runtime can render richer, actionable notifications instead of
//! an opaque title/body pair.
//!
//! Classification has two layers:
//!
//!   1. A *structured* payload understood natively by this terminal. Agents
//!      (or the integration snippets we ship under `dist/agent-tty/`) can emit
//!      a notification whose title or body is prefixed with `agent-tty:`
//!      followed by `key=value` pairs separated by `;`, for example:
//!
//!          agent-tty:event=needs_confirmation;agent=claude;project=myrepo
//!
//!      This is the high fidelity path: the agent tells us exactly what
//!      happened.
//!
//!   2. A *heuristic* text classifier that inspects the title/body of a plain
//!      OSC 9 / OSC 777 notification. This is the fallback for agents that only
//!      emit a generic human-readable message.
//!
//! The classifier is intentionally allocation free and runs in the core so the
//! result can be passed through the apprt C ABI to every application runtime
//! (macOS, GTK, ...).

const std = @import("std");

/// The semantic type of an agent event.
///
/// Backed by `c_int` so it can be used as-is across the embedding API.
///
/// IMPORTANT: Any changes here must update include/ghostty.h
/// (ghostty_agent_event_kind_e).
pub const EventKind = enum(c_int) {
    /// We could not determine the kind of event.
    unknown = 0,
    /// Informational, no action required from the user.
    info = 1,
    /// The agent is blocked waiting for the user to confirm, approve, or
    /// answer a question. This is the most actionable state.
    needs_confirmation = 2,
    /// The agent finished a turn / task and is now idle.
    turn_complete = 3,
    /// The agent hit an error or failure.
    @"error" = 4,
};

/// Which agent produced the event, when known.
///
/// Backed by `c_int` so it can be used as-is across the embedding API.
///
/// IMPORTANT: Any changes here must update include/ghostty.h (ghostty_agent_e).
pub const Agent = enum(c_int) {
    unknown = 0,
    claude = 1,
    codex = 2,
    cursor = 3,
    gemini = 4,
    aider = 5,
    trae = 6,
    agy = 7,
};

/// The result of classifying a notification.
pub const Result = struct {
    kind: EventKind = .unknown,
    agent: Agent = .unknown,

    /// When a structured payload carries an explicit project label this is
    /// set and should take precedence over the surface's working directory.
    ///
    /// This is borrowed from the input `body`/`title` and is therefore only
    /// valid for as long as those inputs are.
    project: ?[]const u8 = null,
};

/// Marker that prefixes a structured agent-tty payload.
pub const structured_prefix = "agent-tty:";

/// Classify a desktop notification into a semantic agent event.
pub fn classify(title: []const u8, body: []const u8) Result {
    // The structured payload always wins when present.
    if (structured(title, body)) |result| return result;

    // Otherwise fall back to a best-effort heuristic.
    return .{
        .agent = detectAgent(title, body),
        .kind = detectKind(title, body),
    };
}

/// Parse a structured `agent-tty:` payload if present in the title or body.
fn structured(title: []const u8, body: []const u8) ?Result {
    const payload = blk: {
        if (std.mem.indexOf(u8, body, structured_prefix)) |i| {
            break :blk body[i + structured_prefix.len ..];
        }
        if (std.mem.indexOf(u8, title, structured_prefix)) |i| {
            break :blk title[i + structured_prefix.len ..];
        }
        return null;
    };

    var result: Result = .{};
    var it = std.mem.splitScalar(u8, payload, ';');
    while (it.next()) |pair_raw| {
        const pair = std.mem.trim(u8, pair_raw, " \t\r\n");
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const key = std.mem.trim(u8, pair[0..eq], " \t");
        const val = std.mem.trim(u8, pair[eq + 1 ..], " \t\r\n");
        if (std.mem.eql(u8, key, "event")) {
            result.kind = parseEventKind(val);
        } else if (std.mem.eql(u8, key, "agent")) {
            result.agent = parseAgent(val);
        } else if (std.mem.eql(u8, key, "project") and val.len > 0) {
            result.project = val;
        }
    }
    return result;
}

/// Map a structured `event=` value to an `EventKind`.
fn parseEventKind(val: []const u8) EventKind {
    const eql = std.ascii.eqlIgnoreCase;
    if (eql(val, "needs_confirmation") or
        eql(val, "confirm") or
        eql(val, "permission") or
        eql(val, "approval") or
        eql(val, "approval-requested") or
        eql(val, "approval_requested") or
        eql(val, "waiting") or
        eql(val, "question")) return .needs_confirmation;
    if (eql(val, "turn_complete") or
        eql(val, "complete") or
        eql(val, "completed") or
        eql(val, "done") or
        eql(val, "finished") or
        eql(val, "stop") or
        eql(val, "agent-turn-complete") or
        eql(val, "agent_turn_complete")) return .turn_complete;
    if (eql(val, "error") or
        eql(val, "failed") or
        eql(val, "failure")) return .@"error";
    if (eql(val, "info")) return .info;
    return .unknown;
}

/// Map a structured `agent=` value to an `Agent`.
fn parseAgent(val: []const u8) Agent {
    const eql = std.ascii.eqlIgnoreCase;
    if (eql(val, "claude") or eql(val, "claude-code") or eql(val, "claudecode")) return .claude;
    if (eql(val, "codex")) return .codex;
    if (eql(val, "cursor") or eql(val, "cursor-agent")) return .cursor;
    if (eql(val, "gemini")) return .gemini;
    if (eql(val, "aider")) return .aider;
    if (eql(val, "trae") or eql(val, "traecli") or eql(val, "trae-cli")) return .trae;
    if (eql(val, "agy") or eql(val, "antigravity") or eql(val, "google-antigravity") or eql(val, "antigravity-cli")) return .agy;
    return .unknown;
}

/// Detect which agent produced a plain notification from its text.
fn detectAgent(title: []const u8, body: []const u8) Agent {
    if (matchesAny(title, body, &.{"claude"})) return .claude;
    if (matchesAny(title, body, &.{"codex"})) return .codex;
    if (matchesAny(title, body, &.{"cursor"})) return .cursor;
    if (matchesAny(title, body, &.{"gemini"})) return .gemini;
    if (matchesAny(title, body, &.{"aider"})) return .aider;
    if (matchesAny(title, body, &.{"trae"})) return .trae;
    if (matchesAny(title, body, &.{"traecli"})) return .trae;
    if (matchesAny(title, body, &.{"antigravity"})) return .agy;
    return .unknown;
}

const confirmation_keywords = [_][]const u8{
    "permission",
    "approve",
    "approval",
    "confirm",
    "(y/n)",
    "y/n",
    "waiting for",
    "waiting on",
    "awaiting",
    "needs your",
    "need your",
    "your input",
    "your approval",
    "allow",
    "proceed?",
    "continue?",
    "do you want",
    "would you like",
    "requires approval",
    "requesting permission",
};

const completion_keywords = [_][]const u8{
    "complete",
    "completed",
    "finished",
    "is done",
    "all done",
    "task done",
    "ready for review",
    "turn complete",
    "succeeded",
    "success",
};

const error_keywords = [_][]const u8{
    "error",
    "failed",
    "failure",
    "exception",
    "panic",
    "crashed",
    "aborted",
};

/// Best-effort heuristic classification of a plain notification.
fn detectKind(title: []const u8, body: []const u8) EventKind {
    const conf = matchesAny(title, body, &confirmation_keywords);
    const comp = matchesAny(title, body, &completion_keywords);
    const err = matchesAny(title, body, &error_keywords);

    // Confirmation is the most actionable state, so it wins outright.
    if (conf) return .needs_confirmation;
    // An error wins over completion unless the message also indicates the
    // task completed (e.g. "completed with no errors").
    if (err and !comp) return .@"error";
    if (comp) return .turn_complete;
    if (err) return .@"error";
    return if (title.len > 0 or body.len > 0) .info else .unknown;
}

/// Returns true if any needle appears (case-insensitively) in title or body.
fn matchesAny(title: []const u8, body: []const u8, needles: []const []const u8) bool {
    for (needles) |n| {
        if (containsIgnoreCase(title, n)) return true;
        if (containsIgnoreCase(body, n)) return true;
    }
    return false;
}

/// Case-insensitive substring search.
fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

test "classify: structured payload wins" {
    const r = classify("", "agent-tty:event=needs_confirmation;agent=claude;project=myrepo");
    try std.testing.expectEqual(EventKind.needs_confirmation, r.kind);
    try std.testing.expectEqual(Agent.claude, r.agent);
    try std.testing.expect(r.project != null);
    try std.testing.expectEqualStrings("myrepo", r.project.?);
}

test "classify: structured payload embedded in body with trailing message" {
    const r = classify("Codex", "agent-tty:event=turn_complete;agent=codex");
    try std.testing.expectEqual(EventKind.turn_complete, r.kind);
    try std.testing.expectEqual(Agent.codex, r.agent);
    try std.testing.expect(r.project == null);
}

test "classify: heuristic waiting for input" {
    const r = classify("Claude Code", "Claude is waiting for your input");
    try std.testing.expectEqual(EventKind.needs_confirmation, r.kind);
    try std.testing.expectEqual(Agent.claude, r.agent);
}

test "classify: heuristic permission prompt" {
    const r = classify("Claude Code", "Claude needs your permission to run Bash");
    try std.testing.expectEqual(EventKind.needs_confirmation, r.kind);
}

test "classify: heuristic completion" {
    const r = classify("Codex", "Agent turn complete");
    try std.testing.expectEqual(EventKind.turn_complete, r.kind);
    try std.testing.expectEqual(Agent.codex, r.agent);
}

test "classify: heuristic error" {
    const r = classify("Cursor", "Command failed with exit code 1");
    try std.testing.expectEqual(EventKind.@"error", r.kind);
    try std.testing.expectEqual(Agent.cursor, r.agent);
}

test "classify: completion with no errors is not an error" {
    const r = classify("", "Task completed with no errors");
    try std.testing.expectEqual(EventKind.turn_complete, r.kind);
}

test "classify: generic message is info" {
    const r = classify("", "Hello world");
    try std.testing.expectEqual(EventKind.info, r.kind);
    try std.testing.expectEqual(Agent.unknown, r.agent);
}

test "classify: empty is unknown" {
    const r = classify("", "");
    try std.testing.expectEqual(EventKind.unknown, r.kind);
}

test "classify: structured project label overrides" {
    const r = classify("agent-tty:event=error;agent=aider;project=backend", "ignored body");
    try std.testing.expectEqual(EventKind.@"error", r.kind);
    try std.testing.expectEqual(Agent.aider, r.agent);
    try std.testing.expectEqualStrings("backend", r.project.?);
}

test "classify: structured traecli agent" {
    const r = classify("TraeCli", "agent-tty:event=needs_confirmation;agent=traecli;project=myapp");
    try std.testing.expectEqual(EventKind.needs_confirmation, r.kind);
    try std.testing.expectEqual(Agent.trae, r.agent);
    try std.testing.expectEqualStrings("myapp", r.project.?);
}

test "classify: heuristic traecli" {
    const r = classify("TraeCli", "TraeCli is waiting for your input");
    try std.testing.expectEqual(EventKind.needs_confirmation, r.kind);
    try std.testing.expectEqual(Agent.trae, r.agent);
}

test "classify: structured trae agent variant" {
    const r = classify("", "agent-tty:event=turn_complete;agent=trae");
    try std.testing.expectEqual(EventKind.turn_complete, r.kind);
    try std.testing.expectEqual(Agent.trae, r.agent);
}

test "classify: structured agy agent" {
    const r = classify("Antigravity", "agent-tty:event=turn_complete;agent=agy;project=adeck");
    try std.testing.expectEqual(EventKind.turn_complete, r.kind);
    try std.testing.expectEqual(Agent.agy, r.agent);
    try std.testing.expectEqualStrings("adeck", r.project.?);
}

test "classify: heuristic antigravity" {
    const r = classify("Antigravity", "Antigravity is waiting for your approval");
    try std.testing.expectEqual(EventKind.needs_confirmation, r.kind);
    try std.testing.expectEqual(Agent.agy, r.agent);
}

test "ghostty.h EventKind" {
    const lib = @import("../lib/main.zig");
    try lib.checkGhosttyHEnum(EventKind, "GHOSTTY_AGENT_EVENT_");
}

test "ghostty.h Agent" {
    const lib = @import("../lib/main.zig");
    try lib.checkGhosttyHEnum(Agent, "GHOSTTY_AGENT_");
}
