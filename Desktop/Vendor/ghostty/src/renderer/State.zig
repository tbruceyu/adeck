//! This is the render state that is given to a renderer.

const State = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Inspector = @import("../inspector/main.zig").Inspector;
const terminalpkg = @import("../terminal/main.zig");
const inputpkg = @import("../input.zig");
const renderer = @import("../renderer.zig");
const size = terminalpkg.size;

/// The mutex that must be held while reading any of the data in the
/// members of this state. Note that the state itself is NOT protected
/// by the mutex and is NOT thread-safe, only the members values of the
/// state (i.e. the terminal, devmode, etc. values).
mutex: *std.Io.Mutex,

/// The terminal data.
terminal: *terminalpkg.Terminal,

/// The terminal inspector, if any. This will be null while the inspector
/// is not active and will be set when it is active.
inspector: ?*Inspector = null,

/// Dead key state. This will render the current dead key preedit text
/// over the cursor. This currently only ever renders a single codepoint.
/// Preedit can in theory be multiple codepoints long but that is left as
/// a future exercise.
preedit: ?Preedit = null,

/// Mouse state. This only contains state relevant to what renderers
/// need about the mouse.
mouse: Mouse = .{},

/// An optional command-line flash set when jumping to a block from the history
/// sidebar. It is a selection tracked on the primary screen (block history is a
/// primary-screen concept) and is cleared on the next key/scroll/mouse input or
/// after a short timeout.
block_highlight: ?terminalpkg.Selection = null,

/// Start time for `block_highlight`, used to clear the flash after 1 second.
block_highlight_started_at: ?std.Io.Timestamp = null,

/// Inline command autosuggestion ("ghost text") shown after the cursor at a
/// shell prompt. The renderer computes this each frame from the command
/// engine (see `agentic_launcher/Commands.zig`) and stores the suffix here;
/// `Surface` reads it to accept the suggestion (Right Arrow at end-of-line or
/// `Ctrl-E`). Owned by the renderer's allocator; guarded by `mutex`.
autosuggest: ?Autosuggest = null,

/// Dirty screen state waiting to be published to remote clients. This mirrors
/// terminal dirty flags before the renderer clears them, so remote streaming can
/// send bounded incremental updates instead of repeatedly formatting full
/// snapshots.
remote_dirty: RemoteDirty = .{},

/// The number of threads currently waiting to acquire `mutex` via
/// `lockDemand`. This is not protected by the mutex; it is read by
/// hot lock/unlock loops (the IO parse thread) in `yieldToDemand` to
/// decide whether to hand the mutex off before relocking it.
demand: std.atomic.Value(u32) = .init(0),

/// Handoff generation counter. Incremented (with a futex wake) by
/// `unlockDemand` after a demanding waiter releases the mutex, so that
/// `yieldToDemand` knows the waiter had its turn.
handoff_gen: std.atomic.Value(u32) = .init(0),

/// How long `yieldToDemand` sleeps waiting for a demanding waiter to
/// take its turn before giving up. This bounds how long the IO parse
/// thread can stall if a wake is lost or the waiter is descheduled; a
/// demanding critical section (the renderer's frame snapshot) is
/// microseconds, so one millisecond is generous.
const handoff_timeout_ns = 1 * std.time.ns_per_ms;

/// Acquire `mutex` while signaling demand for it. Use this instead of
/// locking the mutex directly on threads that must not be starved by
/// a hot lock/unlock loop (the renderer's frame snapshot). Must be
/// released with `unlockDemand`; releasing with `mutex.unlock` keeps
/// the data safe but makes parked `yieldToDemand` callers wait out
/// their full timeout.
///
/// Both `std.Io.Mutex` and os_unfair_lock are unfair: a running
/// thread that unlocks and immediately relocks beats a sleeping
/// waiter every time, because the waiter must first be woken and
/// scheduled. Under sustained pty output the IO parse thread is
/// exactly such a loop, so without this signal the renderer can
/// starve for as long as the output lasts.
pub fn lockDemand(self: *State, io: std.Io) void {
    _ = self.demand.fetchAdd(1, .monotonic);
    self.mutex.lockUncancelable(io);
    const prev = self.demand.fetchSub(1, .monotonic);
    assert(prev > 0);
}

/// Release `mutex` acquired via `lockDemand` and notify hot loops
/// parked in `yieldToDemand` that the demanding waiter had its turn.
pub fn unlockDemand(self: *State, io: std.Io) void {
    self.mutex.unlock(io);
    _ = self.handoff_gen.fetchAdd(1, .monotonic);
    io.futexWake(u32, &self.handoff_gen.raw, 1);
}

/// Called by hot lock/unlock loops between critical sections, with
/// `mutex` NOT held: if a `lockDemand` waiter exists, sleep until it
/// has acquired and released the mutex (or the timeout passes). This
/// is the handoff that unfair mutexes never do on their own.
///
/// The orderings here are all monotonic because these atomics are a
/// scheduling heuristic, not a synchronization boundary: the mutex
/// itself orders the protected data, and the timeout bounds any
/// staleness.
pub fn yieldToDemand(self: *State, io: std.Io) void {
    if (self.demand.load(.monotonic) == 0) return;

    // Snapshot the generation before rechecking demand: if the waiter
    // acquires and releases between our check and the wait below, the
    // generation no longer matches and timedWait returns immediately.
    const gen = self.handoff_gen.load(.monotonic);
    if (self.demand.load(.monotonic) == 0) return;
    io.futexWaitTimeout(
        u32,
        &self.handoff_gen.raw,
        gen,
        .{ .duration = .{ .raw = .fromNanoseconds(handoff_timeout_ns), .clock = .awake } },
    ) catch {};
}

/// The suffix of an inline command autosuggestion (the part after what the
/// user has typed so far).
pub const Autosuggest = struct {
    /// The suffix codepoints to render / accept.
    codepoints: []const u21 = &.{},

    pub fn deinit(self: *const Autosuggest, alloc: Allocator) void {
        alloc.free(self.codepoints);
    }

    pub fn clone(self: *const Autosuggest, alloc: Allocator) !Autosuggest {
        return .{ .codepoints = try alloc.dupe(u21, self.codepoints) };
    }
};

pub const RemoteDirty = struct {
    pub const max_tracked_rows: usize = 256;

    active: bool = false,
    full: bool = false,
    any: bool = false,
    cursor_dirty: bool = false,
    notified: bool = false,
    last_screen_is_alt: ?bool = null,
    has_active_top: bool = false,
    last_active_top_node: usize = 0,
    last_active_top_y: size.CellCountInt = 0,
    has_cursor_state: bool = false,
    last_cursor_x: size.CellCountInt = 0,
    last_cursor_y: size.CellCountInt = 0,
    last_cursor_visible: bool = true,
    last_cursor_style: u8 = 0,
    row_bits: [4]u64 = .{ 0, 0, 0, 0 },

    pub fn cursorStyleCode(style: terminalpkg.Screen.CursorStyle, blinking: bool) u8 {
        return switch (style) {
            .block, .block_hollow => if (blinking) 1 else 2,
            .underline => if (blinking) 3 else 4,
            .bar => if (blinking) 5 else 6,
        };
    }

    pub fn setActive(self: *RemoteDirty, active: bool) void {
        self.active = active;
        if (active) {
            self.last_screen_is_alt = null;
            self.has_active_top = false;
            self.last_active_top_node = 0;
            self.last_active_top_y = 0;
            self.has_cursor_state = false;
            self.cursor_dirty = false;
            self.markFull();
        } else {
            self.full = false;
            self.any = false;
            self.cursor_dirty = false;
            self.notified = false;
            self.last_screen_is_alt = null;
            self.has_active_top = false;
            self.last_active_top_node = 0;
            self.last_active_top_y = 0;
            self.has_cursor_state = false;
            self.last_cursor_x = 0;
            self.last_cursor_y = 0;
            self.last_cursor_visible = true;
            self.last_cursor_style = 0;
            self.row_bits = .{ 0, 0, 0, 0 };
        }
    }

    pub fn markFull(self: *RemoteDirty) void {
        self.full = true;
        self.any = false;
        self.cursor_dirty = false;
        self.has_active_top = false;
        self.has_cursor_state = false;
        self.row_bits = .{ 0, 0, 0, 0 };
    }

    pub fn recordActiveTop(self: *RemoteDirty, node_addr: usize, y: size.CellCountInt) void {
        self.has_active_top = true;
        self.last_active_top_node = node_addr;
        self.last_active_top_y = y;
    }

    pub fn activeTopChanged(self: RemoteDirty, node_addr: usize, y: size.CellCountInt) bool {
        return self.has_active_top and (self.last_active_top_node != node_addr or self.last_active_top_y != y);
    }

    pub fn recordCursorState(
        self: *RemoteDirty,
        x: size.CellCountInt,
        y: size.CellCountInt,
        visible: bool,
        style: u8,
    ) void {
        self.has_cursor_state = true;
        self.last_cursor_x = x;
        self.last_cursor_y = y;
        self.last_cursor_visible = visible;
        self.last_cursor_style = style;
    }

    pub fn cursorStateChanged(
        self: RemoteDirty,
        x: size.CellCountInt,
        y: size.CellCountInt,
        visible: bool,
        style: u8,
    ) bool {
        return self.has_cursor_state and (self.last_cursor_x != x or
            self.last_cursor_y != y or
            self.last_cursor_visible != visible or
            self.last_cursor_style != style);
    }

    pub fn markCursor(self: *RemoteDirty) void {
        if (self.full) return;
        self.cursor_dirty = true;
        self.any = true;
    }

    pub fn markRow(self: *RemoteDirty, row: size.CellCountInt) void {
        if (self.full) return;
        const idx: usize = @intCast(row);
        if (idx >= max_tracked_rows) {
            self.markFull();
            return;
        }
        const word = idx / 64;
        const bit: u6 = @intCast(idx % 64);
        self.row_bits[word] |= (@as(u64, 1) << bit);
        self.any = true;
    }

    pub fn markAllRows(self: *RemoteDirty, row_count: size.CellCountInt) void {
        if (self.full) return;
        const count: usize = @intCast(row_count);
        if (count == 0) return;
        if (count > max_tracked_rows) {
            self.markFull();
            return;
        }
        var row: usize = 0;
        while (row < count) : (row += 1) {
            const word = row / 64;
            const bit: u6 = @intCast(row % 64);
            self.row_bits[word] |= (@as(u64, 1) << bit);
        }
        self.any = true;
    }

    pub fn isRowDirty(self: RemoteDirty, row: size.CellCountInt) bool {
        const idx: usize = @intCast(row);
        if (idx >= max_tracked_rows) return false;
        const word = idx / 64;
        const bit: u6 = @intCast(idx % 64);
        return (self.row_bits[word] & (@as(u64, 1) << bit)) != 0;
    }

    pub fn dirtyRowCount(self: RemoteDirty) usize {
        var total: usize = 0;
        for (self.row_bits) |word| {
            total += @popCount(word);
        }
        return total;
    }

    pub fn claimNotification(self: *RemoteDirty) bool {
        if (!self.active or self.notified or (!self.full and !self.any and !self.cursor_dirty)) return false;
        self.notified = true;
        return true;
    }

    pub fn releaseNotification(self: *RemoteDirty) void {
        self.notified = false;
    }

    pub fn clear(self: *RemoteDirty) void {
        self.full = false;
        self.any = false;
        self.cursor_dirty = false;
        self.notified = false;
        self.row_bits = .{ 0, 0, 0, 0 };
    }
};

test "remote dirty notification is edge triggered" {
    var dirty: RemoteDirty = .{};
    dirty.setActive(true);
    try std.testing.expect(dirty.claimNotification());
    try std.testing.expect(!dirty.claimNotification());
    dirty.markRow(2);
    try std.testing.expect(!dirty.claimNotification());
    dirty.releaseNotification();
    try std.testing.expect(dirty.claimNotification());
    dirty.clear();
    dirty.markRow(3);
    try std.testing.expect(dirty.claimNotification());
    dirty.setActive(false);
    try std.testing.expect(!dirty.claimNotification());
}

test "remote dirty tracks sparse rows without marking intermediate rows" {
    var dirty: RemoteDirty = .{};
    dirty.setActive(true);
    dirty.clear();
    dirty.markRow(0);
    dirty.markRow(23);
    dirty.markRow(130);
    try std.testing.expect(!dirty.full);
    try std.testing.expect(dirty.any);
    try std.testing.expect(dirty.isRowDirty(0));
    try std.testing.expect(!dirty.isRowDirty(1));
    try std.testing.expect(!dirty.isRowDirty(22));
    try std.testing.expect(dirty.isRowDirty(23));
    try std.testing.expect(dirty.isRowDirty(130));
    try std.testing.expectEqual(@as(usize, 3), dirty.dirtyRowCount());

    // Exceeding tracked row capacity falls back to a full snapshot.
    dirty.markRow(256);
    try std.testing.expect(dirty.full);
}

test "remote dirty markAllRows marks active rows without triggering full reset" {
    var dirty: RemoteDirty = .{};
    dirty.setActive(true);
    dirty.clear();
    dirty.markAllRows(24);
    try std.testing.expect(!dirty.full);
    try std.testing.expect(dirty.any);
    try std.testing.expectEqual(@as(usize, 24), dirty.dirtyRowCount());
    try std.testing.expect(dirty.isRowDirty(0));
    try std.testing.expect(dirty.isRowDirty(23));
    try std.testing.expect(!dirty.isRowDirty(24));
}

pub const Mouse = struct {
    /// The point on the viewport where the mouse currently is. We use
    /// viewport points to avoid the complexity of mapping the mouse to
    /// the renderer state.
    point: ?terminalpkg.point.Coordinate = null,

    /// The tracked terminal selection currently hovered as a link.
    link_selection: ?LinkSelection = null,

    /// The mods that are currently active for the last mouse event.
    /// This could really just be mods in general and we probably will
    /// move it out of mouse state at some point.
    mods: inputpkg.Mods = .{},

    /// An owned selection tied to the screen that owns its tracked pins.
    const LinkSelection = struct {
        selection: terminalpkg.Selection,
        screen_key: terminalpkg.ScreenSet.Key,
        screen_generation: usize,
    };

    /// Replace the hovered link selection with a tracked copy.
    ///
    /// The input selection must be untracked. Tracking is required because
    /// this state persists across frames while the terminal may reflow or
    /// reclaim pages.
    pub fn setLinkSelection(
        self: *Mouse,
        screens: *terminalpkg.ScreenSet,
        selection_: ?terminalpkg.Selection,
    ) Allocator.Error!void {
        self.clearLinkSelection(screens);

        const selection = selection_ orelse return;
        std.debug.assert(!selection.tracked());

        const screen_key = screens.active_key;
        self.link_selection = .{
            .selection = try selection.track(screens.active),
            .screen_key = screen_key,
            .screen_generation = screens.generation(screen_key),
        };
    }

    /// Release the tracked pins if their owning screen still exists.
    pub fn clearLinkSelection(
        self: *Mouse,
        screens: *terminalpkg.ScreenSet,
    ) void {
        const link = self.link_selection orelse return;
        self.link_selection = null;

        if (screens.generation(link.screen_key) != link.screen_generation) return;
        const screen = screens.get(link.screen_key) orelse return;
        link.selection.deinit(screen);
    }

    /// Return the hovered selection only while its tracked pins are valid
    /// for the active screen.
    pub fn activeLinkSelection(
        self: *const Mouse,
        screens: *const terminalpkg.ScreenSet,
    ) ?terminalpkg.Selection {
        const link = self.link_selection orelse return null;
        if (screens.active_key != link.screen_key) return null;
        if (screens.generation(link.screen_key) != link.screen_generation) return null;
        _ = screens.get(link.screen_key) orelse return null;
        if (link.selection.start().garbage or link.selection.end().garbage) return null;
        return link.selection;
    }
};

/// The pre-edit state. See Surface.preeditCallback for more information.
pub const Preedit = struct {
    /// The codepoints to render as preedit text.
    codepoints: []const Codepoint = &.{},

    /// A single codepoint to render as preedit text.
    pub const Codepoint = struct {
        codepoint: u21,
        wide: bool = false,
    };

    /// Deinit this preedit that was cre
    pub fn deinit(self: *const Preedit, alloc: Allocator) void {
        alloc.free(self.codepoints);
    }

    /// Allocate a copy of this preedit in the given allocator..
    pub fn clone(self: *const Preedit, alloc: Allocator) !Preedit {
        return .{
            .codepoints = try alloc.dupe(Codepoint, self.codepoints),
        };
    }

    /// The width in cells of all codepoints in the preedit.
    pub fn width(self: *const Preedit) usize {
        var result: usize = 0;
        for (self.codepoints) |cp| {
            result += if (cp.wide) 2 else 1;
        }

        return result;
    }

    /// Range returns the start and end x position of the preedit text
    /// along with any codepoint offset necessary to fit the preedit
    /// into the available space.
    pub fn range(
        self: *const Preedit,
        start: terminalpkg.size.CellCountInt,
        max: terminalpkg.size.CellCountInt,
    ) struct {
        start: terminalpkg.size.CellCountInt,
        end: terminalpkg.size.CellCountInt,
        cp_offset: usize,
    } {
        // If our width is greater than the number of cells we have
        // then we need to adjust our codepoint start to a point where
        // our width would be less than the number of cells we have.
        const w, const cp_offset = width: {
            // max is inclusive, so we need to add 1 to it.
            const max_width = max - start + 1;

            // Rebuild our width in reverse order. This is because we want
            // to offset by the end cells, not the start cells (if we have to).
            var w: terminalpkg.size.CellCountInt = 0;
            for (0..self.codepoints.len) |i| {
                const reverse_i = self.codepoints.len - i - 1;
                const cp = self.codepoints[reverse_i];
                w += if (cp.wide) 2 else 1;
                if (w > max_width) {
                    break :width .{ w, reverse_i };
                }
            }

            // Width fit in the max width so no offset necessary.
            break :width .{ w, 0 };
        };

        // If our preedit goes off the end of the screen, we adjust it so
        // that it shifts left.
        const end = if (w > 0) start + (w - 1) else start;
        const start_offset = if (end > max) end - max else 0;
        return .{
            .start = start -| start_offset,
            .end = end -| start_offset,
            .cp_offset = cp_offset,
        };
    }
};

const test_hangul_ga: u21 = 0xAC00; // U+AC00 HANGUL SYLLABLE GA

test "preedit range covers exact cell width" {
    const testing = std.testing;

    {
        const p: Preedit = .{
            .codepoints = &.{.{ .codepoint = 'a' }},
        };
        const range = p.range(2, 9);
        try testing.expectEqual(@as(terminalpkg.size.CellCountInt, 2), range.start);
        try testing.expectEqual(@as(terminalpkg.size.CellCountInt, 2), range.end);
        try testing.expectEqual(@as(usize, 0), range.cp_offset);
    }

    {
        const p: Preedit = .{
            .codepoints = &.{.{ .codepoint = test_hangul_ga, .wide = true }},
        };
        const range = p.range(2, 9);
        try testing.expectEqual(@as(terminalpkg.size.CellCountInt, 2), range.start);
        try testing.expectEqual(@as(terminalpkg.size.CellCountInt, 3), range.end);
        try testing.expectEqual(@as(usize, 0), range.cp_offset);
    }
}

test "preedit range shifts left at right edge" {
    const testing = std.testing;

    const p: Preedit = .{
        .codepoints = &.{.{ .codepoint = test_hangul_ga, .wide = true }},
    };
    const range = p.range(9, 9);
    try testing.expectEqual(@as(terminalpkg.size.CellCountInt, 8), range.start);
    try testing.expectEqual(@as(terminalpkg.size.CellCountInt, 9), range.end);
    try testing.expectEqual(@as(usize, 0), range.cp_offset);
}

test "mouse link selection tracks page lifecycle" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var terminal: terminalpkg.Terminal = try .init(alloc, .{
        .cols = 5,
        .rows = 2,
    });
    defer terminal.deinit(alloc);

    const screen = terminal.screens.active;
    const initial_pin_count = screen.pages.countTrackedPins();
    const start = screen.pages.pin(.{ .active = .{ .x = 0, .y = 0 } }).?;
    const end = screen.pages.pin(.{ .active = .{ .x = 1, .y = 0 } }).?;

    var mouse: Mouse = .{};
    defer mouse.clearLinkSelection(&terminal.screens);
    try mouse.setLinkSelection(
        &terminal.screens,
        .init(start, end, false),
    );

    try testing.expectEqual(initial_pin_count + 2, screen.pages.countTrackedPins());
    try testing.expect(mouse.activeLinkSelection(&terminal.screens).?.tracked());

    // Reset reclaims the old pages and marks external tracked pins as garbage.
    // The renderer must stop using the selection rather than dereference it.
    screen.reset();
    try testing.expect(mouse.activeLinkSelection(&terminal.screens) == null);

    mouse.clearLinkSelection(&terminal.screens);
    try testing.expectEqual(initial_pin_count, screen.pages.countTrackedPins());
}

test "remote dirty tracks active top scroll changes" {
    const testing = std.testing;

    var dirty: RemoteDirty = .{};
    dirty.setActive(true);
    try testing.expect(dirty.full);
    try testing.expect(!dirty.has_active_top);

    dirty.clear();
    dirty.recordActiveTop(0x1000, 4);
    try testing.expect(dirty.has_active_top);
    try testing.expect(!dirty.activeTopChanged(0x1000, 4));
    try testing.expect(dirty.activeTopChanged(0x1000, 5));
    try testing.expect(dirty.activeTopChanged(0x2000, 4));

    dirty.markFull();
    try testing.expect(!dirty.has_active_top);
    try testing.expect(!dirty.activeTopChanged(0x2000, 5));

    dirty.recordActiveTop(0x3000, 1);
    dirty.setActive(false);
    try testing.expect(!dirty.has_active_top);
    try testing.expectEqual(@as(usize, 0), dirty.last_active_top_node);
}

test "remote dirty tracks cursor movement, visibility, and style changes" {
    const testing = std.testing;

    try testing.expectEqual(@as(u8, 1), RemoteDirty.cursorStyleCode(.block, true));
    try testing.expectEqual(@as(u8, 2), RemoteDirty.cursorStyleCode(.block_hollow, false));
    try testing.expectEqual(@as(u8, 3), RemoteDirty.cursorStyleCode(.underline, true));
    try testing.expectEqual(@as(u8, 4), RemoteDirty.cursorStyleCode(.underline, false));
    try testing.expectEqual(@as(u8, 5), RemoteDirty.cursorStyleCode(.bar, true));
    try testing.expectEqual(@as(u8, 6), RemoteDirty.cursorStyleCode(.bar, false));

    var dirty: RemoteDirty = .{};
    dirty.setActive(true);
    dirty.clear();
    dirty.recordCursorState(12, 4, true, 5);
    try testing.expect(!dirty.cursorStateChanged(12, 4, true, 5));
    try testing.expect(dirty.cursorStateChanged(13, 4, true, 5));
    try testing.expect(dirty.cursorStateChanged(12, 5, true, 5));
    try testing.expect(dirty.cursorStateChanged(12, 4, false, 5));
    try testing.expect(dirty.cursorStateChanged(12, 4, true, 1));

    dirty.markCursor();
    try testing.expect(dirty.cursor_dirty);
    try testing.expect(dirty.any);
    try testing.expect(!dirty.full);
    try testing.expectEqual(@as(usize, 0), dirty.dirtyRowCount());
    try testing.expect(dirty.claimNotification());

    dirty.clear();
    try testing.expect(!dirty.cursor_dirty);
    try testing.expect(!dirty.any);
    try testing.expect(dirty.has_cursor_state);
}
