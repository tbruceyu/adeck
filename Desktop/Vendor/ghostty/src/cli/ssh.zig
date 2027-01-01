const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const cli_args = @import("args.zig");
const diagnostics = @import("diagnostics.zig");
const Action = @import("ghostty.zig").Action;
const DiskCache = @import("ssh_cache.zig").DiskCache;
const ssh_marks = @import("ssh_marks.zig");
const internal_os = @import("../os/main.zig");
const terminfopkg = @import("../terminfo/main.zig");
const global = @import("../global.zig");

const log = std.log.scoped(.ssh);

const usage =
    \\Usage: adeck +ssh [flags] [--] <ssh args...>
    \\
    \\Flags:
    \\  --forward-env[=bool]  Send Ghostty env vars to the remote. Default: true.
    \\  --terminfo[=bool]     Install Ghostty terminfo on first connect. Default: true.
    \\  --cache[=bool]        Use the terminfo install cache. Default: true.
    \\  --ssh=<path>          Path to the ssh binary. Default: first `ssh` on PATH.
    \\  --doctor              Inspect resolved ssh_config, ControlMaster, and bootstrap decisions without connecting.
    \\  --verbose             Print +ssh status lines to stderr.
    \\  --help                Show full help.
    \\
    \\ssh flags and the destination go after +ssh's own flags (or after `--`).
    \\
;

pub const Options = struct {
    /// Set by the CLI parser for deinit.
    _arena: ?ArenaAllocator = null,

    /// Send `COLORTERM`, `TERM_PROGRAM`, and `TERM_PROGRAM_VERSION` to
    /// the remote host. Maps to the `ssh-env` shell integration feature.
    @"forward-env": bool = true,

    /// Install Ghostty's terminfo on the remote host and use
    /// `xterm-ghostty` as `TERM` when it's available. Maps to the
    /// `ssh-terminfo` shell integration feature.
    terminfo: bool = true,

    /// When false, both cache read and write are bypassed.
    cache: bool = true,

    /// The wrapped `ssh` binary.
    /// `/`-containing values are treated as paths; otherwise resolved via PATH.
    ssh: []const u8 = "ssh",

    /// When true, print SSH resolution/multiplexing diagnostics and exit without connecting.
    doctor: bool = false,

    /// When true, print verbose output to stderr.
    verbose: bool = false,

    /// Arguments passed through to `ssh` verbatim. Populated by
    /// `parseManuallyHook` when we reach the first non-flag argument (or
    /// an explicit `--`).
    _ssh_args: std.ArrayList([]const u8) = .empty,

    /// Enables arg parsing diagnostics so unknown flags become
    /// diagnostics rather than fatal errors.
    _diagnostics: diagnostics.DiagnosticList = .{},

    pub fn deinit(self: *Options) void {
        if (self._arena) |arena| arena.deinit();
        self.* = undefined;
    }

    /// Enables `-h` and `--help` to work.
    pub fn help(_: Options) !void {
        return Action.help_error;
    }

    /// Manual parse hook. For each argument:
    ///   - If it's a literal `--`, consume everything after it as ssh
    ///     args and stop parsing.
    ///   - If it doesn't start with `--`, this is the start of the ssh
    ///     argv. Consume this arg and everything after as ssh args and
    ///     stop parsing.
    ///   - Otherwise (a `--foo` arg), return true so the generic parser
    ///     handles it as one of our own flags.
    pub fn parseManuallyHook(
        self: *Options,
        alloc: Allocator,
        arg: []const u8,
        iter: anytype,
    ) Allocator.Error!bool {
        if (std.mem.eql(u8, arg, "--")) {
            while (iter.next()) |rest| {
                try self._ssh_args.append(alloc, try alloc.dupe(u8, rest));
            }
            return false;
        }

        if (!std.mem.startsWith(u8, arg, "--")) {
            try self._ssh_args.append(alloc, try alloc.dupe(u8, arg));
            while (iter.next()) |rest| {
                try self._ssh_args.append(alloc, try alloc.dupe(u8, rest));
            }
            return false;
        }

        return true;
    }
};

/// Wrap `ssh` to automatically configure Ghostty terminal integration on
/// remote hosts.
///
/// Any arguments that aren't recognized as `+ssh` flags are passed to
/// the real `ssh` binary unchanged. You can use `--` as an explicit
/// disambiguator if needed, though it's almost never required: `ssh`
/// has no long flags, and `+ssh` defines no short flags, so there's
/// nothing to collide.
///
/// This is typically called via Ghostty's shell integration. When
/// `shell-integration-features` includes `ssh-env` or `ssh-terminfo`,
/// each shell defines an `ssh` function that runs:
///
///     ghostty +ssh <flags> -- "$@"
///
/// You can also run `ghostty +ssh` directly, or alias it yourself (e.g.
/// `alias ssh='ghostty +ssh --'`) if you prefer not to use the shell
/// integration.
///
/// Before it starts `ssh`, `+ssh` can do two pieces of setup. Both are
/// on by default, and each has its own flag:
///
///   1. **Forward Ghostty's environment** (`--forward-env`). Asks `ssh` to
///      send `COLORTERM`, `TERM_PROGRAM`, and `TERM_PROGRAM_VERSION` to the
///      remote host using `SendEnv`. Programs on the remote host can use
///      these to tell that they're running inside Ghostty. The remote
///      server only accepts them if its `sshd_config` allows them:
///
///          AcceptEnv COLORTERM TERM_PROGRAM TERM_PROGRAM_VERSION
///
///   2. **Install Ghostty's terminfo** (`--terminfo`). The first time you
///      connect to a host, `+ssh` copies Ghostty's terminfo entry to it and
///      compiles it with `tic`. This teaches programs on the remote host
///      how to use the `xterm-ghostty` terminal type. Successful installs
///      are cached (see `ghostty +ssh-cache`), so later connections to the
///      same host skip this step.
///
/// SSH authentication messages remain visible during setup, including
/// keyboard-interactive prompts and instructions. Remote installer stderr
/// stays quiet unless `--verbose` is enabled.
///
/// When either flag is enabled, `+ssh` also sets `TERM` for the remote
/// session:
///
///   * `xterm-ghostty` if the terminfo entry was just installed, or if the
///     host is already in the cache.
///
///   * `xterm-256color` in every other case. This includes
///     `--terminfo=false` and installs that fail, for example because the
///     remote host has no `tic`. A failed install prints a warning, and the
///     connection continues. Almost every system knows `xterm-256color`,
///     so it's a safe fallback.
///
/// `+ssh` sets `TERM` in the environment of the `ssh` process instead of
/// passing `-o SetEnv=TERM=...`. `ssh` always sends `TERM` when it opens a
/// remote terminal, so the server doesn't need to allow it with
/// `AcceptEnv`. This also keeps any `SetEnv` lines in your `~/.ssh/config`
/// working. `ssh` only uses the first `SetEnv` it finds, so a `SetEnv` on
/// the command line would quietly replace yours.
///
/// When both flags are disabled, `+ssh` leaves `TERM` alone and runs
/// `ssh` with your environment unchanged.
///
/// Flags:
///
///   * `--forward-env=<bool>`: Send `COLORTERM`, `TERM_PROGRAM`, and
///     `TERM_PROGRAM_VERSION` to the remote host. Default: `true`.
///
///   * `--terminfo=<bool>`: Install Ghostty's terminfo on the first
///     connection to each host, and use `xterm-ghostty` as `TERM` when it's
///     available. Default: `true`.
///
///   * `--cache=<bool>`: Use the terminfo install cache. Default: `true`.
///     When `false`, both the cache read (skip-if-installed) and the
///     cache write (record-on-success) are bypassed, and every
///     connection performs the install. To one-shot reinstall a single
///     host while keeping the cache in use, prefer `ghostty +ssh-cache
///     --remove=<host>` followed by a normal connection.
///
///   * `--ssh=<path>`: Path to the `ssh` binary to execute. Default: the
///     first `ssh` found on `PATH`.
///
///   * `--verbose`: Print +ssh status lines to stderr, and surface
///     remote stderr during the terminfo install.
///
/// Examples:
///
///     # Basic invocation using defaults:
///     ghostty +ssh user@example.com
///
///     # Forward Ghostty env vars but skip the terminfo install.
///     # The remote session uses TERM=xterm-256color:
///     ghostty +ssh --terminfo=false user@example.com
///
///     # Install terminfo but don't send any extra env vars:
///     ghostty +ssh --forward-env=false user@example.com
///
///     # SetEnv lines in your ssh config still apply. With this entry in
///     # ~/.ssh/config:
///     #
///     #   Host dev
///     #       SetEnv EDITOR=vim
///     #
///     # ssh still sends EDITOR=vim, along with the TERM chosen by +ssh:
///     ghostty +ssh dev
///
///     # `ssh` flags (short-form `-p`, etc.) pass through unchanged:
///     ghostty +ssh -p 2222 -i ~/.ssh/id_ed25519 user@example.com
///
///     # Use `--` explicitly if your ssh args might collide with our flags:
///     ghostty +ssh -- --some-rare-ssh-arg user@example.com
///
/// Pass `--verbose` to see what `+ssh` is doing. For cache inspection
/// and management, see `ghostty +ssh-cache`.
///
/// Available since: 1.4.0
pub fn run(alloc_gpa: Allocator) !u8 {
    var opts: Options = .{};
    defer opts.deinit();

    {
        var iter = try cli_args.argsIterator(alloc_gpa, global.args());
        defer iter.deinit();
        try cli_args.parse(Options, alloc_gpa, &opts, &iter);
    }

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_file: std.Io.File = .stderr();
    var stderr_writer = stderr_file.writer(global.io(), &stderr_buffer);
    const stderr = &stderr_writer.interface;

    // Any diagnostic from the arg parser is an unknown flag or bad
    // value. Reject loudly — silently forwarding `--typo` to ssh would
    // produce confusing downstream errors.
    if (!opts._diagnostics.empty()) {
        for (opts._diagnostics.items()) |diag| {
            if (diag.key.len > 0) {
                stderr.print(
                    "Error: unknown flag `--{s}`.\n",
                    .{diag.key},
                ) catch {};
            } else {
                stderr.print("Error: {s}\n", .{diag.message}) catch {};
            }
        }
        stderr.print("\n{s}", .{usage}) catch {};
        stderr.flush() catch {};
        return 2;
    }

    const result = runInner(alloc_gpa, &opts, stderr);

    stderr.flush() catch {};
    return result;
}

fn runInner(
    gpa: Allocator,
    opts: *const Options,
    stderr: *std.Io.Writer,
) !u8 {
    var arena = ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    if (opts._ssh_args.items.len == 0) {
        try stderr.print("Error: no ssh arguments provided.\n\n{s}", .{usage});
        return 2;
    }

    const arg_scan = ssh_marks.scanArgs(opts._ssh_args.items);
    const initial_remote_dir: ?ssh_marks.InitialRemoteDir = blk: {
        const di = arg_scan.dest_index orelse break :blk null;
        if (di + 2 != opts._ssh_args.items.len) break :blk null;
        break :blk ssh_marks.parseGeneratedRemoteCdCommand(alloc, opts._ssh_args.items[di + 1]);
    };
    const base_ssh_args: []const []const u8 = if (initial_remote_dir != null)
        opts._ssh_args.items[0 .. arg_scan.dest_index.? + 1]
    else
        opts._ssh_args.items;
    const resolved_cfg: ?ssh_marks.ResolvedSshConfig = if (arg_scan.dest_index != null and !arg_scan.blocked)
        resolveSshConfig(alloc, opts.ssh, base_ssh_args)
    else
        null;
    const resolved_dest: ?[]const u8 = if (resolved_cfg) |cfg| cfg.hostKey(alloc) else null;

    if (opts.doctor) {
        var doctor_env: std.process.Environ.Map = try global.environMap();
        defer doctor_env.deinit();
        return runDoctor(
            alloc,
            opts,
            arg_scan,
            initial_remote_dir,
            resolved_cfg,
            resolved_dest,
            &doctor_env,
        );
    }

    const session: struct {
        term: []const u8,
        to_cache: ?struct { cache: DiskCache, dest: []const u8 } = null,
    } = session: {
        if (!opts.terminfo or (arg_scan.has_remote_cmd and initial_remote_dir == null)) break :session .{ .term = "xterm-256color" };

        const dest = resolved_dest orelse {
            warnPrint(stderr, "could not resolve ssh destination; skipping terminfo install", .{});
            break :session .{ .term = "xterm-256color" };
        };

        const cache: ?DiskCache = if (opts.cache) cache: {
            const path = DiskCache.defaultPath(alloc, "ghostty") catch |err| {
                warnPrint(stderr, "ghostty terminfo cache unavailable: {t}", .{err});
                break :session .{ .term = "xterm-256color" };
            };
            break :cache .{ .path = path };
        } else null;

        if (cache) |c| {
            const cached = c.contains(
                alloc,
                dest,
                terminfopkg.version,
            ) catch |err| cached: {
                if (DiskCache.isFailure(err)) warnPrint(
                    stderr,
                    "unable to read the cache '{s}': {t}",
                    .{ c.path, err },
                );
                break :cached false;
            };

            if (cached) {
                verbosePrint(opts, stderr, "dest: {s} (cached, skipping install)", .{dest});
                break :session .{ .term = "xterm-ghostty" };
            } else {
                verbosePrint(opts, stderr, "dest: {s} (not cached, will install)", .{dest});
            }
        } else {
            verbosePrint(opts, stderr, "dest: {s} (cache disabled, will install)", .{dest});
        }

        stderr.print("Setting up xterm-ghostty terminfo on {s}...\n", .{dest}) catch {};
        stderr.flush() catch {};

        installRemoteTerminfo(alloc, opts, base_ssh_args, stderr) catch |err| {
            warnPrint(stderr, "failed to install terminfo: {t}", .{err});
            break :session .{ .term = "xterm-256color" };
        };
        break :session .{
            .term = "xterm-ghostty",
            .to_cache = if (cache) |c| .{ .cache = c, .dest = dest } else null,
        };
    };

    var environ_map: std.process.Environ.Map = try global.environMap();
    defer environ_map.deinit();
    const should_set_term = opts.@"forward-env" or opts.terminfo;
    if (should_set_term) try environ_map.put("TERM", session.term);

    const stdin_is_tty = if (builtin.os.tag == .windows) false else std.c.isatty(std.posix.STDIN_FILENO) != 0;
    const surface_id = environ_map.get("ADECK_SURFACE_ID");
    const local_hook_sock = environ_map.get("ADECK_HOOK_SOCKET_PATH");
    const local_rpc_sock = environ_map.get("ADECK_SSH_RPC_SOCK");
    const disable_ctl = if (environ_map.get("ADECK_DISABLE_SSH_CONTROL_MASTER")) |v|
        std.mem.eql(u8, v, "1")
    else
        false;
    const disable_reconnect = if (environ_map.get("ADECK_DISABLE_SSH_AUTO_RECONNECT")) |v|
        std.mem.eql(u8, v, "1")
    else
        false;
    const enable_rpc_channel = if (environ_map.get("ADECK_ENABLE_SSH_RPC_CHANNEL")) |v|
        std.mem.eql(u8, v, "1")
    else
        false;
    const home_dir = environ_map.get("HOME");
    const tmpdir_raw = environ_map.get("TMPDIR") orelse "/tmp";
    const tmpdir = std.mem.trimEnd(u8, tmpdir_raw, "/");

    var extra_opts: std.ArrayList([]const u8) = .empty;
    if (opts.@"forward-env") {
        try extra_opts.appendSlice(alloc, &.{
            "-o", "SendEnv=COLORTERM",
            "-o", "SendEnv=TERM_PROGRAM",
            "-o", "SendEnv=TERM_PROGRAM_VERSION",
        });
    }

    var owned_ctl: ?ssh_marks.MintedControlSocket = null;
    var meta_path: ?[]const u8 = null;
    defer if (meta_path) |mp| ssh_marks.removeSessionMetadata(mp);

    var bootstrap_cmd: ?[]const u8 = null;
    var can_bootstrap = false;

    if (resolved_cfg) |cfg| {
        if (resolved_dest) |host_key| {
            can_bootstrap = ssh_marks.canInjectBootstrapWithRemoteDir(
                arg_scan,
                cfg,
                stdin_is_tty,
                initial_remote_dir != null,
            );
            if (can_bootstrap) {
                var effective_ctl_path: ?[]const u8 = null;
                var control_owned = false;

                // Otty-style host-shared ControlMaster multiplexing: honor any
                // user-configured ControlPath in ~/.ssh/config, respect explicit
                // `ControlMaster no` (or `ADECK_DISABLE_SSH_CONTROL_MASTER=1`),
                // and otherwise share a private `0700` per-host `[mux]` daemon
                // (`ControlPersist=60`, detached `PPID=1` so per-app VPN resets
                // do not tear down the TCP socket and cloned tabs reuse auth).
                switch (ssh_marks.resolveControlMasterPolicy(cfg, disable_ctl)) {
                    .reuse_user => |user_cp| {
                        effective_ctl_path = user_cp;
                    },
                    .mint_ephemeral => {
                        if (ssh_marks.hostControlSocket(alloc, host_key)) |ctl| {
                            owned_ctl = ctl;
                            effective_ctl_path = ctl.socket;
                            control_owned = true;
                            pruneStaleControlSocket(alloc, opts.ssh, ctl.socket, base_ssh_args);
                            const cp_opt = try std.fmt.allocPrint(alloc, "ControlPath={s}", .{ctl.socket});
                            try extra_opts.appendSlice(alloc, &.{
                                "-o", "ControlMaster=auto",
                                "-o", cp_opt,
                                "-o", "ControlPersist=60",
                            });
                        }
                    },
                    .disabled => {},
                }

                // Optional reverse-SSH (`-R`) RPC channel (opt-in via
                // `ADECK_ENABLE_SSH_RPC_CHANNEL=1`; default transport uses ControlMaster).
                var rpc_remote_sock: ?[]const u8 = null;
                if (enable_rpc_channel) {
                    if (local_rpc_sock) |lr_sock| {
                        if (lr_sock.len > 0 and ssh_marks.isSafeToken(lr_sock)) {
                            if (ssh_marks.mintRemoteRpcSocketPath(alloc)) |rr_sock| {
                                rpc_remote_sock = rr_sock;
                                const rpc_fwd = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ rr_sock, lr_sock });
                                try extra_opts.appendSlice(alloc, &.{
                                    "-o", "StreamLocalBindUnlink=yes",
                                    "-o", "ExitOnForwardFailure=no",
                                    "-R", rpc_fwd,
                                });
                            }
                        }
                    }
                }

                // Optionally piggyback `-R <remote-sock>:<local-sock>` when this host
                // has Adeck remote hooks enabled.
                const hook_entry = ssh_marks.lookupEnabledHookHost(alloc, home_dir, cfg.alias, host_key, local_hook_sock);
                var remote_sock: ?[]const u8 = null;
                var hook_host_id: []const u8 = host_key;
                var hook_host_name: []const u8 = if (cfg.alias.len > 0) cfg.alias else cfg.hostname;

                if (hook_entry) |entry| {
                    if (entry.host_id.len > 0) hook_host_id = entry.host_id;
                    if (entry.host_name.len > 0) hook_host_name = entry.host_name;
                    remote_sock = entry.remote_socket;
                    if (local_hook_sock) |local_sock| {
                        if (local_sock.len > 0 and entry.remote_socket.len > 0) {
                            const fwd = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ entry.remote_socket, local_sock });
                            try extra_opts.appendSlice(alloc, &.{
                                "-o", "StreamLocalBindUnlink=yes",
                                "-o", "ExitOnForwardFailure=no",
                                "-R", fwd,
                            });
                        }
                    }
                }

                meta_path = ssh_marks.writeSessionMetadata(
                    alloc,
                    tmpdir,
                    surface_id,
                    cfg,
                    host_key,
                    effective_ctl_path,
                    control_owned,
                    remote_sock,
                    rpc_remote_sock != null,
                );

                // Inject zero-install remote OSC 133 + OSC 7 marks, ephemeral RPC helper,
                // and Adeck env exports.
                const disabled = if (environ_map.get("ADECK_DISABLE_SSH_MARKS")) |v|
                    std.mem.eql(u8, v, "1")
                else
                    false;
                if (!disabled) {
                    if (!arg_scan.has_force_tty) {
                        try extra_opts.append(alloc, "-t");
                    }
                    bootstrap_cmd = ssh_marks.buildBootstrapCommand(alloc, .{
                        .surface_id = surface_id,
                        .host_id = hook_host_id,
                        .host_name = hook_host_name,
                        .remote_socket = remote_sock,
                        .rpc_remote_socket = rpc_remote_sock,
                        .initial_remote_dir = initial_remote_dir,
                    }) catch null;
                }
            }
        }
    }

    const argv = if (bootstrap_cmd) |boot|
        try std.mem.concat(alloc, []const u8, &.{
            &.{opts.ssh},
            extra_opts.items,
            base_ssh_args,
            &.{boot},
        })
    else
        try std.mem.concat(alloc, []const u8, &.{
            &.{opts.ssh},
            extra_opts.items,
            opts._ssh_args.items,
        });
    verbosePrint(opts, stderr, "exec: {f}", .{Joined{ .items = argv }});

    var exit_code: u8 = 0;
    var reconnect_attempt: usize = 0;
    const max_reconnect_attempts: usize = 8;

    while (true) {
        const started_at = std.Io.Timestamp.now(global.io(), .awake).toSeconds();
        exit_code = childExec(argv, if (should_set_term) &environ_map else null) catch |err| {
            try stderr.print("Error: failed to run {s}: {t}\n", .{ argv[0], err });
            return 1;
        };
        const elapsed_secs = std.Io.Timestamp.now(global.io(), .awake).toSeconds() - started_at;
        verbosePrint(opts, stderr, "exit: {d} (elapsed: {d}s)", .{ exit_code, elapsed_secs });

        // Reset backoff when a reconnected session stays alive for >=10s.
        if (elapsed_secs >= 10) {
            reconnect_attempt = 0;
        }

        const should_retry = if (reconnect_attempt == 0)
            ssh_marks.shouldAutoReconnect(can_bootstrap, stdin_is_tty, exit_code, elapsed_secs, disable_reconnect)
        else
            (!disable_reconnect and can_bootstrap and stdin_is_tty and exit_code == 255);

        if (!should_retry or reconnect_attempt >= max_reconnect_attempts) {
            break;
        }

        reconnect_attempt += 1;
        const delay_secs = ssh_marks.reconnectBackoffSeconds(reconnect_attempt);
        const action = waitForReconnectCountdown(stderr, delay_secs);
        switch (action) {
            .cancel => {
                stderr.print("\r\x1b[2K[adeck +ssh] Auto-reconnect cancelled.\r\n", .{}) catch {};
                stderr.flush() catch {};
                break;
            },
            .retry_now => {
                if (owned_ctl) |ctl| {
                    pruneStaleControlSocket(alloc, opts.ssh, ctl.socket, base_ssh_args);
                }
                stderr.print("\r\x1b[2K[adeck +ssh] Reconnecting…\r\n", .{}) catch {};
                stderr.flush() catch {};
            },
        }
    }

    // Attempt to cache (if needed) on a successful ssh execution.
    if (exit_code == 0) if (session.to_cache) |entry| {
        if (entry.cache.add(
            alloc,
            entry.dest,
            terminfopkg.version,
            std.Io.Timestamp.now(global.io(), .real).toSeconds(),
        )) |_| {
            verbosePrint(opts, stderr, "cache: wrote {s}", .{entry.dest});
        } else |err| {
            if (DiskCache.isFailure(err)) {
                warnPrint(
                    stderr,
                    "unable to add '{s}' to the cache '{s}': {t}",
                    .{ entry.dest, entry.cache.path, err },
                );
            } else {
                verbosePrint(
                    opts,
                    stderr,
                    "cache: skipped {s}: {t}",
                    .{ entry.dest, err },
                );
            }
        }
    };

    return exit_code;
}

/// Print a diagnostic breakdown of how `adeck +ssh` interprets the target SSH
/// invocation (resolved `ssh -G` settings, ControlMaster policy, remote `cd`
/// recognition, bootstrap gate, hook host match, and terminfo cache status).
fn runDoctor(
    alloc: Allocator,
    opts: *const Options,
    arg_scan: ssh_marks.ArgScan,
    initial_remote_dir: ?ssh_marks.InitialRemoteDir,
    resolved_cfg: ?ssh_marks.ResolvedSshConfig,
    resolved_dest: ?[]const u8,
    environ_map: *const std.process.Environ.Map,
) !u8 {
    var stdout_buf: [2048]u8 = undefined;
    var stdout_file: std.Io.File = .stdout();
    var stdout_writer = stdout_file.writer(global.io(), &stdout_buf);
    const out = &stdout_writer.interface;

    const stdin_is_tty = if (builtin.os.tag == .windows) false else std.c.isatty(std.posix.STDIN_FILENO) != 0;
    const disable_ctl = if (environ_map.get("ADECK_DISABLE_SSH_CONTROL_MASTER")) |v|
        std.mem.eql(u8, v, "1")
    else
        false;
    const disable_reconnect = if (environ_map.get("ADECK_DISABLE_SSH_AUTO_RECONNECT")) |v|
        std.mem.eql(u8, v, "1")
    else
        false;
    const disable_marks = if (environ_map.get("ADECK_DISABLE_SSH_MARKS")) |v|
        std.mem.eql(u8, v, "1")
    else
        false;
    const enable_rpc = if (environ_map.get("ADECK_ENABLE_SSH_RPC_CHANNEL")) |v|
        std.mem.eql(u8, v, "1")
    else
        false;
    const home_dir = environ_map.get("HOME");
    const local_hook_sock = environ_map.get("ADECK_HOOK_SOCKET_PATH");

    try out.print("adeck +ssh --doctor\n", .{});
    try out.print("  ssh_binary: {s}\n", .{opts.ssh});
    try out.print("  stdin_is_tty: {}\n", .{stdin_is_tty});
    try out.print("  dest_index: {?d}\n", .{arg_scan.dest_index});
    try out.print("  has_remote_cmd: {}\n", .{arg_scan.has_remote_cmd});
    if (initial_remote_dir) |dir| {
        try out.print("  generated_remote_cd: {s} (home_relative={})\n", .{ dir.path, dir.home_relative });
    } else {
        try out.print("  generated_remote_cd: none\n", .{});
    }
    try out.print("  blocked_flag: {}\n", .{arg_scan.blocked});

    if (resolved_cfg) |cfg| {
        try out.print("  resolved_config:\n", .{});
        try out.print("    alias: {s}\n", .{if (cfg.alias.len > 0) cfg.alias else "(empty)"});
        try out.print("    user: {s}\n", .{if (cfg.user.len > 0) cfg.user else "(empty)"});
        try out.print("    hostname: {s}\n", .{if (cfg.hostname.len > 0) cfg.hostname else "(empty)"});
        try out.print("    port: {d}\n", .{cfg.portNumber()});
        try out.print("    host_key: {s}\n", .{resolved_dest orelse "(none)"});
        try out.print("    control_master: {s}\n", .{if (cfg.control_master.len > 0) cfg.control_master else "(unset)"});
        try out.print("    control_path: {s}\n", .{cfg.control_path orelse "none"});
        try out.print("    batch_mode: {}\n", .{cfg.batch_mode});
        try out.print("    request_tty: {s}\n", .{if (cfg.request_tty.len > 0) cfg.request_tty else "(unset)"});
        try out.print("    session_type: {s}\n", .{if (cfg.session_type.len > 0) cfg.session_type else "(unset)"});
        try out.print("    remote_command: {s}\n", .{cfg.remote_command orelse "none"});
        try out.print("    proxy_command: {}\n", .{cfg.proxy_command});

        const decline = ssh_marks.bootstrapDeclineReason(
            arg_scan,
            cfg,
            true,
            initial_remote_dir != null,
        );
        if (decline) |reason| {
            try out.print("  bootstrap (interactive tty): skipped ({s})\n", .{reason});
        } else if (disable_marks) {
            try out.print("  bootstrap (interactive tty): marks disabled (ADECK_DISABLE_SSH_MARKS=1)\n", .{});
        } else {
            try out.print("  bootstrap (interactive tty): enabled\n", .{});
        }

        switch (ssh_marks.resolveControlMasterPolicy(cfg, disable_ctl)) {
            .reuse_user => |p| try out.print("  control_master_policy: reuse_user ({s})\n", .{p}),
            .mint_ephemeral => {
                if (resolved_dest) |hk| {
                    if (builtin.os.tag != .windows) {
                        if (ssh_marks.hostControlSocketPath(alloc, std.c.getuid(), hk)) |paths| {
                            try out.print("  control_master_policy: host_mux ({s}, ControlPersist=60)\n", .{paths.socket});
                        } else {
                            try out.print("  control_master_policy: host_mux (ControlPersist=60)\n", .{});
                        }
                    } else {
                        try out.print("  control_master_policy: disabled (unsupported platform)\n", .{});
                    }
                } else {
                    try out.print("  control_master_policy: host_mux (ControlPersist=60)\n", .{});
                }
            },
            .disabled => try out.print("  control_master_policy: disabled\n", .{}),
        }

        try out.print("  auto_reconnect: {s}\n", .{
            if (disable_reconnect) "disabled (ADECK_DISABLE_SSH_AUTO_RECONNECT=1)" else "enabled (exit 255 after >=3s, R to retry)",
        });

        try out.print("  rpc_channel_policy: {s}\n", .{
            if (enable_rpc) "opt-in enabled (ADECK_ENABLE_SSH_RPC_CHANNEL=1)" else "disabled (ControlMaster default)",
        });

        if (resolved_dest) |host_key| {
            if (ssh_marks.lookupEnabledHookHost(alloc, home_dir, cfg.alias, host_key, local_hook_sock)) |entry| {
                try out.print("  remote_hooks: enabled (host_id={s}, remote_socket={s})\n", .{ entry.host_id, entry.remote_socket });
            } else {
                try out.print("  remote_hooks: not enabled\n", .{});
            }

            if (!opts.terminfo) {
                try out.print("  terminfo: disabled (--terminfo=false)\n", .{});
            } else if (!opts.cache) {
                try out.print("  terminfo: cache disabled (--cache=false)\n", .{});
            } else if (DiskCache.defaultPath(alloc, "ghostty")) |cache_path| {
                const c: DiskCache = .{ .path = cache_path };
                const cached = c.contains(alloc, host_key, terminfopkg.version) catch false;
                try out.print("  terminfo: {s}\n", .{if (cached) "cached (xterm-ghostty)" else "not cached (will install on connect)"});
            } else |_| {
                try out.print("  terminfo: cache unavailable\n", .{});
            }
        }
    } else {
        try out.print("  resolved_config: unavailable (ssh -G skipped or failed)\n", .{});
    }

    try out.flush();
    return 0;
}

/// Remove a dead/stale ControlMaster socket file before launching or
/// reconnecting `ssh` so OpenSSH cleanly establishes a fresh `PPID=1` `[mux]`
/// master instead of failing on a broken socket.
fn pruneStaleControlSocket(
    alloc: Allocator,
    ssh: []const u8,
    socket: []const u8,
    base_ssh_args: []const []const u8,
) void {
    if (builtin.os.tag == .windows) return;
    var sock_z_buf: [128:0]u8 = undefined;
    if (socket.len >= sock_z_buf.len) return;
    @memcpy(sock_z_buf[0..socket.len], socket);
    sock_z_buf[socket.len] = 0;

    var st: std.c.Stat = undefined;
    if (std.c.fstatat(std.c.AT.FDCWD, &sock_z_buf, &st, std.c.AT.SYMLINK_NOFOLLOW) != 0) return;

    const cp_opt = std.fmt.allocPrint(alloc, "ControlPath={s}", .{socket}) catch return;
    const check_argv = std.mem.concat(alloc, []const u8, &.{
        &.{ ssh, "-o", "BatchMode=yes", "-o", cp_opt, "-O", "check" },
        base_ssh_args,
    }) catch return;

    const res = std.process.run(alloc, global.io(), .{ .argv = check_argv }) catch {
        ssh_marks.unlinkControlSocket(socket);
        return;
    };
    switch (res.term) {
        .exited => |rc| if (rc != 0) ssh_marks.unlinkControlSocket(socket),
        else => ssh_marks.unlinkControlSocket(socket),
    }
}

const ReconnectAction = enum {
    retry_now,
    cancel,
};

/// Display an interactive countdown after an unexpected SSH disconnect
/// (`exit 255`). Pressing `r`/`R`/Enter retries immediately; `q`/`Q`/`Ctrl-C`/Esc
/// or terminal hangup cancels cleanly.
fn waitForReconnectCountdown(stderr: *std.Io.Writer, delay_secs: u32) ReconnectAction {
    if (builtin.os.tag == .windows) return .cancel;

    const stdin_fd = std.posix.STDIN_FILENO;
    var orig_termios: std.c.termios = undefined;
    const have_termios = std.c.tcgetattr(stdin_fd, &orig_termios) == 0;
    if (have_termios) {
        var raw = orig_termios;
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ISIG = false;
        _ = std.c.tcsetattr(stdin_fd, .NOW, &raw);
    }
    defer if (have_termios) {
        _ = std.c.tcsetattr(stdin_fd, .NOW, &orig_termios);
    };

    var remaining: i32 = @intCast(delay_secs);
    var sub_ticks: u32 = 0;

    while (remaining > 0) {
        if (sub_ticks == 0) {
            stderr.print(
                "\r\x1b[2K[adeck +ssh] Connection lost. Reconnecting in {d}s… (R: retry now, q/Ctrl-C: stop)",
                .{remaining},
            ) catch {};
            stderr.flush() catch {};
        }

        var pollfds = [_]std.posix.pollfd{.{
            .fd = stdin_fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const n = std.posix.poll(&pollfds, 100) catch return .cancel;
        if (n > 0) {
            if ((pollfds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                return .cancel;
            }
            if ((pollfds[0].revents & std.posix.POLL.IN) != 0) {
                var byte: [1]u8 = undefined;
                const r = std.c.read(stdin_fd, &byte, 1);
                if (r <= 0) return .cancel;
                switch (byte[0]) {
                    'r', 'R', '\r', '\n' => return .retry_now,
                    'q', 'Q', 0x03, 0x04, 0x1b => return .cancel,
                    else => {},
                }
            }
        }

        sub_ticks += 1;
        if (sub_ticks >= 10) {
            sub_ticks = 0;
            remaining -= 1;
        }
    }

    return .retry_now;
}

/// Log to `.ssh` and, if `--verbose`, also print to stderr.
fn verbosePrint(
    opts: *const Options,
    stderr: *std.Io.Writer,
    comptime fmt: []const u8,
    args: anytype,
) void {
    log.debug(fmt, args);
    if (!opts.verbose) return;
    stderr.print("+ssh: " ++ fmt ++ "\n", args) catch return;
    stderr.flush() catch return;
}

/// Log a warning and also print a `Warning: <msg>` line to stderr.
fn warnPrint(
    stderr: *std.Io.Writer,
    comptime fmt: []const u8,
    args: anytype,
) void {
    log.warn(fmt, args);
    stderr.print("Warning: " ++ fmt ++ "\n", args) catch return;
    stderr.flush() catch return;
}

/// Space-joined items, formattable as `{f}`.
const Joined = struct {
    items: []const []const u8,

    pub fn format(self: Joined, writer: *std.Io.Writer) !void {
        for (self.items, 0..) |a, i| {
            if (i > 0) try writer.writeByte(' ');
            try writer.writeAll(a);
        }
    }

    test {
        const testing = std.testing;
        var buf: [128]u8 = undefined;
        {
            var w: std.Io.Writer = .fixed(&buf);
            try w.print("{f}", .{Joined{ .items = &.{} }});
            try testing.expectEqualStrings("", buf[0..w.end]);
        }
        {
            var w: std.Io.Writer = .fixed(&buf);
            try w.print("{f}", .{Joined{ .items = &.{"only"} }});
            try testing.expectEqualStrings("only", buf[0..w.end]);
        }
        {
            var w: std.Io.Writer = .fixed(&buf);
            try w.print("{f}", .{Joined{ .items = &.{ "a", "b", "c" } }});
            try testing.expectEqualStrings("a b c", buf[0..w.end]);
        }
    }
};

fn checkExit(term: std.process.Child.Term, label: []const u8) error{ChildFailed}!void {
    switch (term) {
        .exited => |rc| if (rc != 0) {
            log.warn("{s} exited with non-zero status: {d}", .{ label, rc });
            return error.ChildFailed;
        },
        else => {
            log.warn("{s} terminated abnormally: {}", .{ label, term });
            return error.ChildFailed;
        },
    }
}

/// Run `ssh -G <args>` and parse full resolved SSH configuration.
fn resolveSshConfig(
    alloc: Allocator,
    ssh: []const u8,
    args: []const []const u8,
) ?ssh_marks.ResolvedSshConfig {
    const argv = std.mem.concat(alloc, []const u8, &.{
        &.{ ssh, "-G" },
        args,
    }) catch return null;
    const result = std.process.run(
        alloc,
        global.io(),
        .{ .argv = argv },
    ) catch |err| {
        log.warn("ssh -G spawn failed: {}", .{err});
        return null;
    };
    checkExit(result.term, "ssh -G") catch return null;
    return ssh_marks.ResolvedSshConfig.parse(result.stdout);
}

/// Run `ssh -G <args>` and parse the output for `user` and `hostname`.
/// Returns the resolved `user@hostname`, or null if the destination
/// could not be resolved.
fn resolveDestination(
    alloc: Allocator,
    ssh: []const u8,
    args: []const []const u8,
) ?[]const u8 {
    const cfg = resolveSshConfig(alloc, ssh, args) orelse return null;
    return cfg.hostKey(alloc);
}

/// Parse `ssh -G` output for `user`, `hostname` and `port` and return the
/// formatted `user@hostname`, or `user@hostname:port` when the port isn't
/// the default 22 (`user@[hostname]:port` for an IPv6 address), so that
/// different sshd instances behind one address are cached separately.
/// Returns null if user or hostname is missing or formatting fails.
fn parseDestination(alloc: Allocator, stdout: []const u8) ?[]const u8 {
    var user: []const u8 = "";
    var host: []const u8 = "";
    var port: []const u8 = "";
    var it = std.mem.tokenizeScalar(u8, stdout, '\n');
    while (it.next()) |line| {
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const key = line[0..space];
        const value = line[space + 1 ..];
        if (std.mem.eql(u8, key, "user")) {
            user = value;
        } else if (std.mem.eql(u8, key, "hostname")) {
            host = value;
        } else if (std.mem.eql(u8, key, "port")) {
            port = value;
        }
        if (user.len > 0 and host.len > 0 and port.len > 0) break;
    }

    if (user.len == 0) {
        log.warn("ssh -G output missing user", .{});
        return null;
    }
    if (host.len == 0) {
        log.warn("ssh -G output missing hostname", .{});
        return null;
    }

    if (port.len == 0 or std.mem.eql(u8, port, "22")) {
        return alloc.print("{s}@{s}", .{ user, host }) catch null;
    }

    if (std.mem.indexOfScalar(u8, host, ':') != null) {
        return alloc.print("{s}@[{s}]:{s}", .{ user, host, port }) catch null;
    }
    return alloc.print("{s}@{s}:{s}", .{ user, host, port }) catch null;
}

/// Install Ghostty's terminfo on the remote host over a short-lived SSH
/// ControlMaster connection. The master tears down with the client
/// (`ControlPersist=no`) so no socket lingers.
fn installRemoteTerminfo(
    alloc: Allocator,
    opts: *const Options,
    ssh_args: []const []const u8,
    stderr: *std.Io.Writer,
) !void {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    try terminfopkg.ghostty.encode(&buf.writer);
    const terminfo = buf.written();

    // ControlPath is in TMPDIR with a short, random basename. ssh uses
    // ControlPath as the bind address for a Unix domain socket; macOS
    // limits sockaddr_un.sun_path to ~104 bytes, so keeping the path
    // short leaves margin.
    const control_path = try internal_os.randomTmpPath(alloc, "ghostty-ssh-");
    const control_path_opt = try alloc.print(
        "ControlPath={s}",
        .{control_path},
    );

    // Keep SSH authentication messages visible, including keyboard-interactive
    // instructions while stdin carries terminfo. Only remote installer stderr
    // is suppressed unless --verbose.
    const remote_script = if (opts.verbose)
        \\command -v tic >/dev/null 2>&1 || exit 1
        \\mkdir -p ~/.terminfo 2>/dev/null && tic -x - && exit 0
        \\exit 1
    else
        \\command -v tic >/dev/null 2>&1 || exit 1
        \\mkdir -p ~/.terminfo 2>/dev/null && tic -x - 2>/dev/null && exit 0
        \\exit 1
    ;

    // Set up an SSH ControlMaster scoped to this single install:
    //   - ControlMaster=yes makes our client also act as the master.
    //   - ControlPersist=no tears the master down when our client
    //     exits; no socket lingers on the remote side.
    const argv = try std.mem.concat(alloc, []const u8, &.{
        &.{opts.ssh},
        &.{
            "-o", "ControlMaster=yes",
            "-o", "ControlPersist=no",
            "-o", control_path_opt,
        },
        ssh_args,
        &.{remote_script},
    });
    verbosePrint(opts, stderr, "exec: {f}", .{Joined{ .items = argv }});

    var child = std.process.spawn(global.io(), .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .inherit,
    }) catch |err| {
        log.warn("terminfo install spawn failed: {}", .{err});
        return error.InstallFailed;
    };

    if (child.stdin) |stdin| {
        stdin.writeStreamingAll(global.io(), terminfo) catch {};
        stdin.close(global.io());
        child.stdin = null;
    }

    const term = child.wait(global.io()) catch |err| {
        log.warn("terminfo install wait failed: {}", .{err});
        return error.InstallFailed;
    };
    checkExit(term, "terminfo install") catch return error.InstallFailed;
}

/// Run `argv` with the terminal's stdin, stdout, and stderr, and wait for
/// it to exit. When `environ_map` is null, the child inherits our
/// environment. Otherwise, it replaces the environment entirely.
///
/// Returns the child's exit code, or `128 + signum` if a signal killed it,
/// matching shell convention.
fn childExec(
    argv: []const []const u8,
    environ_map: ?*const std.process.Environ.Map,
) !u8 {
    var child = try std.process.spawn(global.io(), .{
        .argv = argv,
        .environ_map = environ_map,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });

    const term = try child.wait(global.io());
    return switch (term) {
        .exited => |rc| rc,
        .signal => |sig| @as(u8, 128) + @as(u8, @intCast(@min(@backingInt(sig), 127))),
        .stopped, .unknown => 1,
    };
}

fn parseTestArgs(alloc: Allocator, opts: *Options, line: []const u8) !void {
    var iter = try std.process.Args.IteratorGeneral(.{}).init(alloc, line);
    defer iter.deinit();
    try cli_args.parse(Options, alloc, opts, &iter);
}

test "parseManuallyHook: bare destination starts ssh args" {
    const testing = std.testing;
    var opts: Options = .{};
    defer opts.deinit();
    try parseTestArgs(testing.allocator, &opts, "--terminfo=false user@example.com");
    try testing.expectEqual(false, opts.terminfo);
    try testing.expectEqual(true, opts.@"forward-env");
    try testing.expectEqual(@as(usize, 1), opts._ssh_args.items.len);
    try testing.expectEqualStrings("user@example.com", opts._ssh_args.items[0]);
}

test "parseManuallyHook: short ssh flags pass through verbatim" {
    const testing = std.testing;
    var opts: Options = .{};
    defer opts.deinit();
    try parseTestArgs(testing.allocator, &opts, "-p 2222 user@example.com");
    try testing.expectEqual(@as(usize, 3), opts._ssh_args.items.len);
    try testing.expectEqualStrings("-p", opts._ssh_args.items[0]);
    try testing.expectEqualStrings("2222", opts._ssh_args.items[1]);
    try testing.expectEqualStrings("user@example.com", opts._ssh_args.items[2]);
}

test "parseManuallyHook: explicit -- separator" {
    const testing = std.testing;
    var opts: Options = .{};
    defer opts.deinit();
    try parseTestArgs(
        testing.allocator,
        &opts,
        "--verbose -- --some-rare-ssh-arg user@example.com",
    );
    try testing.expectEqual(true, opts.verbose);
    try testing.expectEqual(@as(usize, 2), opts._ssh_args.items.len);
    try testing.expectEqualStrings("--some-rare-ssh-arg", opts._ssh_args.items[0]);
    try testing.expectEqualStrings("user@example.com", opts._ssh_args.items[1]);
}

test "parseDestination: typical ssh -G output" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stdout =
        \\user alice
        \\hostname example.com
        \\port 22
        \\identityfile ~/.ssh/id_ed25519
        \\
    ;
    const result = parseDestination(arena.allocator(), stdout);
    try testing.expectEqualStrings("alice@example.com", result.?);
}

test "parseDestination: hostname before user" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stdout =
        \\hostname example.com
        \\port 22
        \\user alice
        \\
    ;
    const result = parseDestination(arena.allocator(), stdout);
    try testing.expectEqualStrings("alice@example.com", result.?);
}

test "parseDestination: missing hostname returns null" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stdout = "user alice\nport 22\n";
    try testing.expectEqual(@as(?[]const u8, null), parseDestination(arena.allocator(), stdout));
}

test "parseDestination: missing user returns null" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stdout = "hostname example.com\nport 22\n";
    try testing.expectEqual(@as(?[]const u8, null), parseDestination(arena.allocator(), stdout));
}

test "parseDestination: empty input returns null" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(?[]const u8, null), parseDestination(arena.allocator(), ""));
}

test "parseDestination: IPv6 hostname" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stdout = "user alice\nhostname ::1\n";
    const result = parseDestination(arena.allocator(), stdout);
    try testing.expectEqualStrings("alice@::1", result.?);
}

test "parseDestination: non-default port" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stdout =
        \\user alice
        \\hostname example.com
        \\port 2222
        \\
    ;
    const result = parseDestination(arena.allocator(), stdout);
    try testing.expectEqualStrings("alice@example.com:2222", result.?);
}

test "parseDestination: port before hostname" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stdout = "port 2222\nuser alice\nhostname example.com\n";
    const result = parseDestination(arena.allocator(), stdout);
    try testing.expectEqualStrings("alice@example.com:2222", result.?);
}

test "parseDestination: IPv6 hostname with non-default port" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stdout = "user alice\nhostname ::1\nport 2222\n";
    const result = parseDestination(arena.allocator(), stdout);
    try testing.expectEqualStrings("alice@[::1]:2222", result.?);
}

test "parseDestination: result is a valid cache key" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const outputs = [_][]const u8{
        "user alice\nhostname example.com\nport 22\n",
        "user alice\nhostname example.com\nport 2222\n",
        "user alice\nhostname 2001:db8::1\nport 22\n",
        "user alice\nhostname 2001:db8::1\nport 2222\n",
    };
    for (outputs) |stdout| {
        const result = parseDestination(arena.allocator(), stdout).?;
        try testing.expect(DiskCache.isValidCacheKey(result));
    }
}

test {
    _ = ssh_marks;
}
