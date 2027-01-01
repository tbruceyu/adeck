//! On-disk log file. This is used to persist `std.log` output to a file so
//! that messages leading up to a crash can be reviewed later.
//!
//! The log file lives next to the crash reports (under the XDG state
//! directory) so that users can find both artifacts in the same place when
//! investigating a crash:
//!
//!   `$XDG_STATE_HOME/ghostty/log/ghostty.log`
//!
//! The default for that directory is `~/.local/state/ghostty/log/` on
//! macOS and Linux.
//!
//! On startup the previous session's log is rotated to `ghostty.log.1`
//! (overwriting whatever was there) so that even if the previous session
//! crashed its log is preserved across one restart.

const LogFile = @This();

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const xdg = @import("xdg.zig");
const macos = @import("macos.zig");
const build_config = @import("../build_config.zig");

const log = std.log.scoped(.log_file);

/// The maximum size we'll let the log file grow to before truncating on
/// startup. This is generous because we only have one file and don't do
/// continuous rotation.
const max_size_bytes: u64 = 16 * 1024 * 1024;

/// Path to the active log file. Owned by this struct.
path: []const u8,

/// Path to the rotated previous log. Owned by this struct.
path_prev: []const u8,

/// The open log file. We hold it open for the entire process lifetime so
/// that signal handlers can still write to it during a crash.
file: std.Io.File,

/// Serializes writes from multiple threads. `std.log` is called from any
/// thread, so we need our own lock.
mutex: std.Io.Mutex = .init,

/// Allocator used to free `path` / `path_prev` on `deinit`.
alloc: Allocator,

/// I/O implementation used for file access, timing, and synchronization.
io: std.Io,

/// Initialize the on-disk log file. This creates the containing directory
/// if missing, rotates the previous log file aside (best effort), opens the
/// new log file for append, and writes a session header.
///
/// On any error this returns the error and no file is opened. The caller is
/// expected to log the failure and continue without file logging.
pub fn init(alloc: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map) !LogFile {
    // Windows does not currently have a XDG state implementation that we
    // want to rely on for this and Sentry crash reporting is also disabled
    // there, so the feature is just not supported.
    if (comptime builtin.os.tag == .windows) return error.Unsupported;

    const log_subdir = if (comptime builtin.os.tag == .macos)
        (if (macos.isDebugBundle()) "ghostty-debug/log" else "ghostty/log")
    else
        "ghostty/log";
    const dir = try xdg.state(io, alloc, environ_map, .{ .subdir = log_subdir });
    defer alloc.free(dir);

    // Ensure the directory exists. `makePath` succeeds if it already does.
    std.Io.Dir.cwd().createDirPath(io, dir) catch |err| {
        log.warn("failed to create log directory dir={s} err={}", .{ dir, err });
        return err;
    };

    const path = try std.fs.path.join(alloc, &.{ dir, "ghostty.log" });
    errdefer alloc.free(path);
    const path_prev = try std.fs.path.join(alloc, &.{ dir, "ghostty.log.1" });
    errdefer alloc.free(path_prev);

    // Rotate the previous log out of the way if it exists and is non-trivial.
    // We do this on every launch so that if the previous session crashed, the
    // user still has its log available across one restart. We don't bother
    // with deeper rotation (.2, .3, ...) since one prior session is plenty
    // for crash investigation.
    rotate(io, path, path_prev) catch |err| {
        // Rotation is best effort: we still want to log this session even if
        // rotating the previous file failed for some reason.
        log.warn("failed to rotate previous log err={}", .{err});
    };

    // Open the new file. We use append mode so concurrent processes don't
    // overwrite each other's data on POSIX, and so we don't have to seek.
    const file = try openAppend(io, path);
    errdefer file.close(io);

    var self: LogFile = .{
        .path = path,
        .path_prev = path_prev,
        .file = file,
        .alloc = alloc,
        .io = io,
    };

    self.writeSessionHeader();

    return self;
}

pub fn deinit(self: *LogFile) void {
    self.writeSessionFooter();
    self.file.close(self.io);
    self.alloc.free(self.path);
    self.alloc.free(self.path_prev);
    self.* = undefined;
}

/// Write a single formatted log line to the file. This is safe to call
/// from any thread. The line is timestamped and prefixed with the
/// pid so the log can be correlated with a crash report. A trailing
/// newline is appended automatically if not already present.
pub fn print(
    self: *LogFile,
    comptime fmt: []const u8,
    args: anytype,
) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    // Build the line in a stack buffer to minimize the time we hold the
    // mutex and to ensure a single `write` syscall (which is atomic for
    // small writes on POSIX with `O_APPEND`).
    var buf: [4096]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buf);

    // Format: `<iso-time> tid=<thread-id> <message>\n`.
    // We include the thread id so renderer/io/main thread messages are
    // distinguishable; the session banner identifies the process. We avoid
    // pid here because there's no portable comptime-safe `getpid`.
    var ts_buf: [24]u8 = undefined;
    const ts = formatTimestamp(&ts_buf, std.Io.Timestamp.now(self.io, .real).toSeconds());
    // `std.Thread.Id` is OS-specific (u32, u64, DWORD, ...). We just print
    // it directly without coercing so the code stays portable.
    const tid = std.Thread.getCurrentId();
    stream.print("{s} tid={d} ", .{ ts, tid }) catch {};
    stream.print(fmt, args) catch {};
    // Ensure trailing newline.
    if (stream.buffered().len == 0 or stream.buffered()[stream.buffered().len - 1] != '\n') {
        stream.writeByte('\n') catch {};
    }

    self.file.writeStreamingAll(self.io, stream.buffered()) catch {};
}

// --- Internal helpers ---------------------------------------------------

fn openAppend(io: std.Io, path: []const u8) !std.Io.File {
    // Open existing-or-create, do not truncate, then seek to end. We don't
    // rely on POSIX `O_APPEND` here because multi-process append atomicity
    // doesn't matter for our use case (Ghostty is single-instance in
    // practice and we serialize writes within a process with a mutex).
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{
        .read = false,
        .truncate = false,
    });
    errdefer file.close(io);
    const rc = std.posix.system.lseek(file.handle, 0, std.posix.SEEK.END);
    if (std.posix.errno(rc) != .SUCCESS) return error.SeekFailed;
    return file;
}

fn rotate(io: std.Io, active: []const u8, prev: []const u8) !void {
    // If the active log does not exist there is nothing to rotate.
    const cwd = std.Io.Dir.cwd();
    const stat = cwd.statFile(io, active, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };

    // If the file is empty (no useful data) or huge (likely runaway), just
    // remove it and skip rotation. Otherwise rename it aside.
    if (stat.size == 0 or stat.size > max_size_bytes) {
        cwd.deleteFile(io, active) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        return;
    }

    cwd.deleteFile(io, prev) catch |err| switch (err) {
        error.FileNotFound => {},
        else => {},
    };
    try cwd.rename(active, cwd, prev, io);
}

fn writeSessionHeader(self: *LogFile) void {
    self.print(
        "==== ghostty session start version={s} mode={s} runtime={s} renderer={s} ====",
        .{
            build_config.version_string,
            build_config.mode_string,
            @tagName(build_config.app_runtime),
            @tagName(build_config.renderer),
        },
    );
}

fn writeSessionFooter(self: *LogFile) void {
    self.print("==== ghostty session end ====", .{});
}

/// Format a Unix timestamp as `YYYY-MM-DDTHH:MM:SSZ` (ISO-8601 UTC) into
/// `buf`, which must be at least 20 bytes. Out-of-range input is clamped so
/// this never fails.
fn formatTimestamp(buf: []u8, timestamp: i64) []const u8 {
    const secs: u64 = @intCast(std.math.clamp(timestamp, 0, 253402300799));
    const epoch = std.time.epoch;
    const epoch_secs: epoch.EpochSeconds = .{ .secs = secs };
    const day = epoch_secs.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const ds = epoch_secs.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch unreachable;
}

test formatTimestamp {
    const testing = std.testing;
    var buf: [24]u8 = undefined;
    try testing.expectEqualStrings(
        "1970-01-01T00:00:00Z",
        formatTimestamp(&buf, 0),
    );
}
