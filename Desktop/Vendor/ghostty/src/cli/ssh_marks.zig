const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const global = @import("../global.zig");

const log = std.log.scoped(.ssh_marks);

/// Parsed subset of `ssh -G` output used for ControlMaster reuse,
/// fail-closed bootstrap decisions, and session metadata.
pub const ResolvedSshConfig = struct {
    user: []const u8 = "",
    hostname: []const u8 = "",
    port: []const u8 = "",
    alias: []const u8 = "",
    control_path: ?[]const u8 = null,
    control_master: []const u8 = "",
    batch_mode: bool = false,
    request_tty: []const u8 = "",
    session_type: []const u8 = "",
    remote_command: ?[]const u8 = null,
    proxy_command: bool = false,

    pub fn parse(stdout: []const u8) ResolvedSshConfig {
        var cfg: ResolvedSshConfig = .{};
        var it = std.mem.tokenizeScalar(u8, stdout, '\n');
        while (it.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            const key = line[0..space];
            const value = line[space + 1 ..];
            if (std.mem.eql(u8, key, "user")) {
                cfg.user = value;
            } else if (std.mem.eql(u8, key, "hostname")) {
                cfg.hostname = value;
            } else if (std.mem.eql(u8, key, "port")) {
                cfg.port = value;
            } else if (std.mem.eql(u8, key, "host")) {
                cfg.alias = value;
            } else if (std.mem.eql(u8, key, "controlpath")) {
                if (value.len > 0 and !std.mem.eql(u8, value, "none")) {
                    cfg.control_path = value;
                }
            } else if (std.mem.eql(u8, key, "controlmaster")) {
                cfg.control_master = value;
            } else if (std.mem.eql(u8, key, "batchmode")) {
                cfg.batch_mode = std.mem.eql(u8, value, "yes");
            } else if (std.mem.eql(u8, key, "requesttty")) {
                cfg.request_tty = value;
            } else if (std.mem.eql(u8, key, "sessiontype")) {
                cfg.session_type = value;
            } else if (std.mem.eql(u8, key, "remotecommand")) {
                if (value.len > 0 and !std.mem.eql(u8, value, "none")) {
                    cfg.remote_command = value;
                }
            } else if (std.mem.eql(u8, key, "proxycommand")) {
                cfg.proxy_command = value.len > 0 and !std.mem.eql(u8, value, "none");
            }
        }
        return cfg;
    }

    pub fn hostKey(self: ResolvedSshConfig, alloc: Allocator) ?[]const u8 {
        if (self.user.len == 0 or self.hostname.len == 0) return null;
        if (self.port.len == 0 or std.mem.eql(u8, self.port, "22")) {
            return std.fmt.allocPrint(alloc, "{s}@{s}", .{ self.user, self.hostname }) catch null;
        }
        if (std.mem.indexOfScalar(u8, self.hostname, ':') != null) {
            return std.fmt.allocPrint(alloc, "{s}@[{s}]:{s}", .{ self.user, self.hostname, self.port }) catch null;
        }
        return std.fmt.allocPrint(alloc, "{s}@{s}:{s}", .{ self.user, self.hostname, self.port }) catch null;
    }

    pub fn portNumber(self: ResolvedSshConfig) u16 {
        if (self.port.len == 0) return 22;
        return std.fmt.parseInt(u16, self.port, 10) catch 22;
    }
};

/// Result of scanning OpenSSH argv to separate connection options/destination
/// from any explicit remote command. Fails closed when uncertain.
pub const ArgScan = struct {
    /// Index of the destination argument inside the input slice, if found.
    dest_index: ?usize = null,
    /// True if any token appears after the destination (i.e. a remote command).
    has_remote_cmd: bool = false,
    /// True if any flag forbids interactive TTY shell bootstrapping.
    blocked: bool = false,
    /// True if `-t` was already passed.
    has_force_tty: bool = false,
};

/// OpenSSH single-letter flags that take a separate value argument.
/// Matches OpenSSH 9.x/10.x (including `-P tag`).
fn takesValue(ch: u8) bool {
    return switch (ch) {
        'B', 'b', 'c', 'D', 'E', 'e', 'F', 'I', 'i', 'J', 'L', 'l', 'm', 'O', 'o', 'P', 'p', 'Q', 'R', 'S', 'W', 'w' => true,
        else => false,
    };
}

fn isBlockingFlag(ch: u8) bool {
    return switch (ch) {
        'T', 'N', 'n', 'f', 'W', 'O', 'G', 'V', 's' => true,
        else => false,
    };
}

/// Scan `ssh` arguments (excluding the `ssh` binary itself) to determine whether
/// this invocation is a plain interactive shell session.
pub fn scanArgs(args: []const []const u8) ArgScan {
    var result: ArgScan = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const tok = args[i];
        if (std.mem.eql(u8, tok, "--")) {
            i += 1;
            if (i < args.len) {
                result.dest_index = i;
                result.has_remote_cmd = (i + 1 < args.len);
            }
            return result;
        }
        if (tok.len < 2 or tok[0] != '-') {
            result.dest_index = i;
            result.has_remote_cmd = (i + 1 < args.len);
            return result;
        }
        const body = tok[1..];
        for (body, 0..) |ch, off| {
            if (ch == 't') result.has_force_tty = true;
            if (isBlockingFlag(ch)) result.blocked = true;
            if (takesValue(ch)) {
                // If the value is attached to this token, consume the rest of the token;
                // otherwise consume the next argv element.
                if (off + 1 == body.len) {
                    if (i + 1 >= args.len) {
                        result.blocked = true;
                        return result;
                    }
                    i += 1;
                }
                break;
            }
        }
    }
    return result;
}

/// Unquoted remote directory extracted from Adeck's generated interactive
/// remote `cd` command (`cd -- '<dir>' 2>/dev/null; exec "$SHELL" -l`).
pub const InitialRemoteDir = struct {
    path: []const u8,
    home_relative: bool,
};

const generated_cd_prefix = "cd -- ";
const generated_cd_home_prefix = "\"$HOME\"/";
const generated_cd_suffix = " 2>/dev/null; exec \"$SHELL\" -l";

/// Unquotes a single POSIX single-quoted literal (`'...'`, where embedded
/// single quotes are encoded strictly as `'\''`). Fails closed on any other
/// syntax or ASCII control byte.
fn parsePosixSingleQuoted(alloc: Allocator, literal: []const u8) ?[]const u8 {
    if (literal.len < 2 or literal[0] != '\'' or literal[literal.len - 1] != '\'') return null;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    const end = literal.len - 1;
    while (i < end) {
        const ch = literal[i];
        if (ch < 0x20 or ch == 0x7f) return null;
        if (ch == '\'') {
            if (i + 3 < end and literal[i + 1] == '\\' and literal[i + 2] == '\'' and literal[i + 3] == '\'') {
                out.append(alloc, '\'') catch return null;
                i += 4;
                continue;
            }
            return null;
        }
        out.append(alloc, ch) catch return null;
        i += 1;
    }
    if (out.items.len == 0) return null;
    return out.items;
}

/// Strictly parses Adeck's generated remote directory wrapper command
/// (`cd -- '<abs>' 2>/dev/null; exec "$SHELL" -l` or
/// `cd -- "$HOME"/'<rel>' 2>/dev/null; exec "$SHELL" -l`).
/// Returns null on any other remote command so bootstrap injection continues
/// to fail closed for arbitrary user-supplied commands.
pub fn parseGeneratedRemoteCdCommand(alloc: Allocator, command: []const u8) ?InitialRemoteDir {
    if (command.len <= generated_cd_prefix.len + generated_cd_suffix.len) return null;
    if (!std.mem.startsWith(u8, command, generated_cd_prefix)) return null;
    if (!std.mem.endsWith(u8, command, generated_cd_suffix)) return null;
    const middle = command[generated_cd_prefix.len .. command.len - generated_cd_suffix.len];
    if (std.mem.startsWith(u8, middle, generated_cd_home_prefix)) {
        const quoted = middle[generated_cd_home_prefix.len..];
        const rel = parsePosixSingleQuoted(alloc, quoted) orelse return null;
        return .{ .path = rel, .home_relative = true };
    }
    const abs = parsePosixSingleQuoted(alloc, middle) orelse return null;
    if (abs[0] != '/') return null;
    return .{ .path = abs, .home_relative = false };
}

/// Decision for SSH ControlMaster multiplexing made by `adeck +ssh`.
pub const ControlMasterPolicy = union(enum) {
    /// Reuse the user's configured `ControlPath` without overriding it.
    reuse_user: []const u8,
    /// Mint a private per-session `0700` ControlMaster socket under `/tmp`.
    mint_ephemeral,
    /// Disable ControlMaster multiplexing (user configured `ControlMaster=no`
    /// or set `ADECK_DISABLE_SSH_CONTROL_MASTER=1`).
    disabled,
};

/// Resolve whether `adeck +ssh` should reuse a user-configured ControlPath,
/// mint an ephemeral per-session ControlMaster socket (default, Otty-style),
/// or leave ControlMaster disabled.
pub fn resolveControlMasterPolicy(
    cfg: ResolvedSshConfig,
    disable_ctl_env: bool,
) ControlMasterPolicy {
    if (disable_ctl_env or std.mem.eql(u8, cfg.control_master, "no")) {
        return .disabled;
    }
    if (cfg.control_path) |user_cp| {
        return .{ .reuse_user = user_cp };
    }
    return .mint_ephemeral;
}

/// Explain why `canInjectBootstrapWithRemoteDir` would decline bootstrap
/// injection, or return null when injection is permitted.
pub fn bootstrapDeclineReason(
    scan: ArgScan,
    cfg: ResolvedSshConfig,
    stdin_is_tty: bool,
    has_generated_remote_cd: bool,
) ?[]const u8 {
    if (!stdin_is_tty) return "stdin is not a TTY";
    if (scan.dest_index == null) return "no SSH destination found";
    if (scan.blocked) return "blocking SSH flag present (-T/-N/-n/-f/-W/-O/-G/-V/-s)";
    if (scan.has_remote_cmd and !has_generated_remote_cd) return "explicit user remote command present";
    if (cfg.batch_mode) return "BatchMode=yes";
    if (std.mem.eql(u8, cfg.request_tty, "no") or std.mem.eql(u8, cfg.request_tty, "false")) return "RequestTTY=no";
    if (std.mem.eql(u8, cfg.session_type, "none") or std.mem.eql(u8, cfg.session_type, "subsystem")) return "SessionType is none or subsystem";
    if (cfg.remote_command != null) return "RemoteCommand configured in ssh_config";
    return null;
}

/// Fail-closed gate deciding whether `+ssh` may inject the zero-install
/// remote shell marks bootstrap and ControlMaster options.
pub fn canInjectBootstrap(
    scan: ArgScan,
    cfg: ResolvedSshConfig,
    stdin_is_tty: bool,
) bool {
    return canInjectBootstrapWithRemoteDir(scan, cfg, stdin_is_tty, false);
}

/// Fail-closed bootstrap gate that also allows Adeck's own generated
/// interactive `cd -- ...; exec "$SHELL" -l` remote directory command.
pub fn canInjectBootstrapWithRemoteDir(
    scan: ArgScan,
    cfg: ResolvedSshConfig,
    stdin_is_tty: bool,
    has_generated_remote_cd: bool,
) bool {
    return bootstrapDeclineReason(scan, cfg, stdin_is_tty, has_generated_remote_cd) == null;
}

/// Validate that a value contains only safe ASCII identifier/path characters
/// before embedding into the remote `sh -c '...'` bootstrap.
pub fn isSafeToken(value: []const u8) bool {
    if (value.len == 0 or value.len > 256) return false;
    for (value) |c| {
        const ok = (c >= 'A' and c <= 'Z') or
            (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or
            c == '-' or c == '_' or c == '.' or c == ':' or c == '@' or c == '/' or c == '+';
        if (!ok) return false;
    }
    return true;
}

/// Zero-install remote shell marks script for bash and zsh.
/// Removes its own temp directory on startup, sources the user's normal rc,
/// emits OSC 133 A/B/C/D prompt marks and OSC 7 file://$HOSTNAME$PWD.
const sh_marks_script =
    \\[ -z "${ADECK_MARKS_DIR:-}" ] || {
    \\    command rm -f "$ADECK_MARKS_DIR/.zshenv"
    \\    command rmdir "$ADECK_MARKS_DIR"
    \\} 2>/dev/null
    \\unset ADECK_MARKS_DIR
    \\__adeck_osc7() {
    \\    local h="${HOSTNAME:-$(uname -n 2>/dev/null)}"
    \\    [ -n "$h" ] || h="remote"
    \\    printf '\033]7;file://%s%s\007' "$h" "$PWD"
    \\}
    \\if [ -n "${BASH_VERSION:-}" ]; then
    \\    [ -r "$HOME/.bashrc" ] && . "$HOME/.bashrc"
    \\    __adeck_seen=
    \\    __adeck_armed=
    \\    __adeck_status() { __adeck_exit=$?; __adeck_armed=; }
    \\    __adeck_prompt() {
    \\        [ -z "$__adeck_seen" ] || printf '\033]133;D;%d;aid=%s\007' "$__adeck_exit" "$$"
    \\        __adeck_seen=1
    \\        __adeck_osc7
    \\        printf '\033]133;A;aid=%s\007' "$$"
    \\        case "$PS1" in *'133;B'*) ;; *) PS1="$PS1"'\[\033]133;B\007\]' ;; esac
    \\        if [ -n "$__adeck_ps0" ]; then
    \\            case "$PS0" in *'133;C'*) ;; *) PS0="$PS0"'\[\033]133;C\007\]' ;; esac
    \\        else
    \\            __adeck_armed=1
    \\        fi
    \\    }
    \\    __adeck_ps0=
    \\    if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )); then
    \\        __adeck_ps0=1
    \\    else
    \\        __adeck_preexec() {
    \\            [ -n "$__adeck_armed" ] && [ -z "$COMP_LINE" ] || return 0
    \\            case "$BASH_COMMAND" in __adeck_*) return 0 ;; esac
    \\            __adeck_armed=
    \\            printf '\033]133;C\007'
    \\        }
    \\        trap __adeck_preexec DEBUG
    \\    fi
    \\    if [[ "$(declare -p PROMPT_COMMAND 2>/dev/null)" == "declare -a"* ]]; then
    \\        PROMPT_COMMAND=(__adeck_status "${PROMPT_COMMAND[@]}" __adeck_prompt)
    \\    else
    \\        PROMPT_COMMAND="__adeck_status"$'\n'"${PROMPT_COMMAND:-:}"$'\n'"__adeck_prompt"
    \\    fi
    \\elif [ -n "${ZSH_VERSION:-}" ]; then
    \\    if [ -n "${ADECK_ZSH_ZDOTDIR+x}" ]; then
    \\        export ZDOTDIR="$ADECK_ZSH_ZDOTDIR"
    \\        unset ADECK_ZSH_ZDOTDIR
    \\    else
    \\        unset ZDOTDIR
    \\    fi
    \\    [ -r "${ZDOTDIR:-$HOME}/.zshenv" ] && . "${ZDOTDIR:-$HOME}/.zshenv"
    \\    if [[ -o interactive ]]; then
    \\        __adeck_ran=
    \\        __adeck_line_init_orig=
    \\        __adeck_line_init() {
    \\            builtin printf '\033]133;B\007'
    \\            [[ -z "$__adeck_line_init_orig" ]] || "$__adeck_line_init_orig"
    \\        }
    \\        __adeck_precmd() {
    \\            local s=$?
    \\            [[ -z "$__adeck_ran" ]] || builtin printf '\033]133;D;%d;aid=%s\007' "$s" "$$"
    \\            __adeck_osc7
    \\            builtin printf '\033]133;A;aid=%s\007' "$$"
    \\            __adeck_ran=
    \\            precmd_functions=("${(@)precmd_functions:#__adeck_precmd}" __adeck_precmd)
    \\            if [[ "${widgets[zle-line-init]-}" != user:__adeck_line_init ]]; then
    \\                __adeck_line_init_orig=
    \\                case "${widgets[zle-line-init]-}" in
    \\                    user:*) __adeck_line_init_orig="${widgets[zle-line-init]#user:}" ;;
    \\                esac
    \\                builtin zle -N zle-line-init __adeck_line_init
    \\            fi
    \\        }
    \\        __adeck_preexec() {
    \\            __adeck_ran=1
    \\            builtin printf '\033]133;C\007'
    \\        }
    \\        precmd_functions+=(__adeck_precmd)
    \\        preexec_functions+=(__adeck_preexec)
    \\    fi
    \\fi
    \\
;

/// Zero-install remote shell marks script for fish.
const fish_marks_script =
    \\if set -q ADECK_MARKS_DIR
    \\    command rm -f "$ADECK_MARKS_DIR/.zshenv" 2>/dev/null
    \\    command rmdir "$ADECK_MARKS_DIR" 2>/dev/null
    \\    set -e ADECK_MARKS_DIR
    \\end
    \\function __adeck_fish_prompt --on-event fish_prompt
    \\    set -l s $status
    \\    if set -q __adeck_fish_ran
    \\        printf '\033]133;D;%d;aid=%s\007' "$s" "$fish_pid"
    \\        set -e __adeck_fish_ran
    \\    end
    \\    set -l h (hostname 2>/dev/null)
    \\    test -n "$h"; or set h remote
    \\    printf '\033]7;file://%s%s\007' "$h" "$PWD"
    \\    printf '\033]133;A;aid=%s\007' "$fish_pid"
    \\end
    \\function __adeck_fish_preexec --on-event fish_preexec
    \\    set -g __adeck_fish_ran 1
    \\    printf '\033]133;C\007'
    \\end
    \\
;

pub const BootstrapEnv = struct {
    surface_id: ?[]const u8 = null,
    host_id: ?[]const u8 = null,
    host_name: ?[]const u8 = null,
    remote_socket: ?[]const u8 = null,
    rpc_remote_socket: ?[]const u8 = null,
    initial_remote_dir: ?InitialRemoteDir = null,
};

/// Zero-install stdlib-only Python 3 remote RPC helper launched over `-R`.
/// Mirrors `AdeckCore/RemoteSSHHelperScript.swift`: receives a 256-bit random
/// token over the `LOCAL_PEERPID`-verified stream and serves only allowlisted
/// image/file/git RPCs (never arbitrary shell execution). Exits immediately on EOF.
const remote_rpc_helper_py =
    \\import hmac, json, os, shutil, socket, stat, struct, subprocess, sys, tempfile, time
    \\MAX_HDR = 262144
    \\MAX_PAYLOAD = 26214400
    \\MAX_IMG = 20971520
    \\MAX_RETAINED_IMGS = 50
    \\IMG_TTL_SECS = 86400
    \\VALID_EXTS = {"png", "jpg", "jpeg", "gif", "webp", "bmp", "tif", "tiff", "heic", "heif", "avif"}
    \\ALLOWED_GIT_SUBCMDS = {
    \\    "status", "diff", "log", "rev-parse", "branch", "show", "ls-files",
    \\    "check-ignore", "add", "restore", "reset", "commit", "stash", "fetch",
    \\    "pull", "push", "checkout", "switch", "merge", "rebase", "rev-list",
    \\    "symbolic-ref", "config", "tag", "blame", "remote", "cherry-pick", "revert",
    \\}
    \\ALLOWED_AGENT_CLIS = {
    \\    "claude", "codex", "cursor-agent", "agent", "gemini", "agy", "opencode",
    \\    "copilot", "kimi", "kiro", "kiro-cli", "qodercli", "traecli", "traex",
    \\    "hermes", "pi",
    \\}
    \\def recv_exact(sock, n):
    \\    buf = bytearray()
    \\    while len(buf) < n:
    \\        chunk = sock.recv(n - len(buf))
    \\        if not chunk:
    \\            return None
    \\        buf.extend(chunk)
    \\    return bytes(buf)
    \\def recv_frame(sock):
    \\    raw_len = recv_exact(sock, 4)
    \\    if raw_len is None:
    \\        return None
    \\    (hlen,) = struct.unpack("!I", raw_len)
    \\    if hlen == 0 or hlen > MAX_HDR:
    \\        raise ValueError("invalid header length")
    \\    hraw = recv_exact(sock, hlen)
    \\    if hraw is None:
    \\        return None
    \\    hdr = json.loads(hraw.decode("utf-8"))
    \\    plen = int(hdr.get("payload_bytes", 0) or 0)
    \\    if plen < 0 or plen > MAX_PAYLOAD:
    \\        raise ValueError("invalid payload length")
    \\    payload = recv_exact(sock, plen) if plen > 0 else b""
    \\    if payload is None:
    \\        return None
    \\    return hdr, payload
    \\def send_frame(sock, hdr, payload=b""):
    \\    if payload:
    \\        hdr["payload_bytes"] = len(payload)
    \\    hraw = json.dumps(hdr, separators=(",", ":")).encode("utf-8")
    \\    sock.sendall(struct.pack("!I", len(hraw)) + hraw + payload)
    \\def detect_image_magic(b):
    \\    if len(b) < 12:
    \\        return False
    \\    if b.startswith(b"\x89PNG\r\n\x1a\n") or b[:3] == b"\xff\xd8\xff":
    \\        return True
    \\    if b[:6] in (b"GIF87a", b"GIF89a") or (b[:4] == b"RIFF" and b[8:12] == b"WEBP"):
    \\        return True
    \\    if b[:2] == b"BM" or b[:4] in (b"II*\x00", b"MM\x00*"):
    \\        return True
    \\    if b[4:8] == b"ftyp" and b[8:12].lower() in (b"heic", b"heix", b"hevc", b"hevx", b"mif1", b"msf1", b"avif", b"avis"):
    \\        return True
    \\    return False
    \\def ensure_image_cache_dir():
    \\    xdg = os.environ.get("XDG_CACHE_HOME", "").strip()
    \\    base = xdg if xdg else os.path.join(os.path.expanduser("~"), ".cache")
    \\    primary = os.path.join(base, "adeck", "pasted-images")
    \\    try:
    \\        os.makedirs(primary, mode=0o700, exist_ok=True)
    \\        os.chmod(primary, 0o700)
    \\        return primary
    \\    except OSError:
    \\        fb = f"/tmp/adeck-images-{os.getuid()}"
    \\        os.makedirs(fb, mode=0o700, exist_ok=True)
    \\        st = os.lstat(fb)
    \\        if stat.S_ISLNK(st.st_mode) or st.st_uid != os.getuid():
    \\            raise PermissionError("unsafe fallback image cache dir")
    \\        os.chmod(fb, 0o700)
    \\        return fb
    \\def prune_image_cache(cache_dir):
    \\    try:
    \\        now = time.time()
    \\        entries = []
    \\        with os.scandir(cache_dir) as it:
    \\            for e in it:
    \\                if e.name.startswith(".") or not e.is_file(follow_symlinks=False):
    \\                    continue
    \\                try:
    \\                    mt = e.stat(follow_symlinks=False).st_mtime
    \\                except OSError:
    \\                    continue
    \\                if now - mt > IMG_TTL_SECS:
    \\                    try:
    \\                        os.unlink(e.path)
    \\                    except OSError:
    \\                        pass
    \\                else:
    \\                    entries.append((mt, e.path))
    \\        if len(entries) > MAX_RETAINED_IMGS:
    \\            entries.sort(key=lambda x: x[0])
    \\            for _, p in entries[: len(entries) - MAX_RETAINED_IMGS]:
    \\                try:
    \\                    os.unlink(p)
    \\                except OSError:
    \\                    pass
    \\    except OSError:
    \\        pass
    \\def sanitize_filename(name):
    \\    base = os.path.basename(str(name or ""))
    \\    clean = "".join(c for c in base if c.isalnum() or c in "._-")
    \\    if not clean or clean.startswith("."):
    \\        clean = f"pasted-{int(time.time())}.png"
    \\    parts = clean.rsplit(".", 1)
    \\    ext = parts[1].lower() if len(parts) == 2 and parts[1].lower() in VALID_EXTS else "png"
    \\    stem = parts[0][:64] if parts[0] else f"pasted-{int(time.time())}"
    \\    return f"{stem}.{ext}"
    \\def expand(p):
    \\    return os.path.expanduser(str(p or ""))
    \\def main():
    \\    if len(sys.argv) < 2:
    \\        return
    \\    try:
    \\        os.setsid()
    \\    except OSError:
    \\        pass
    \\    sock_path = sys.argv[1]
    \\    os.umask(0o077)
    \\    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    \\    connected = False
    \\    for _ in range(40):
    \\        try:
    \\            s.connect(sock_path)
    \\            connected = True
    \\            break
    \\        except OSError:
    \\            time.sleep(0.1)
    \\    if not connected:
    \\        return
    \\    uploads = {}
    \\    def cleanup_uploads():
    \\        for st in list(uploads.values()):
    \\            try:
    \\                st["fh"].close()
    \\            except Exception:
    \\                pass
    \\            try:
    \\                os.unlink(st["tmp"])
    \\            except OSError:
    \\                pass
    \\        uploads.clear()
    \\    try:
    \\        first = recv_frame(s)
    \\        if first is None:
    \\            return
    \\        hdr, _ = first
    \\        if hdr.get("op") != "hello":
    \\            return
    \\        token = str(hdr.get("token") or "")
    \\        if len(token) < 32:
    \\            send_frame(s, {"id": hdr.get("id", 0), "ok": False, "error": "invalid_token"})
    \\            return
    \\        cache_dir = ensure_image_cache_dir()
    \\        send_frame(s, {"id": hdr.get("id", 0), "ok": True, "v": 1, "uid": os.getuid(), "home": os.path.expanduser("~"), "cache_dir": cache_dir})
    \\        while True:
    \\            frame = recv_frame(s)
    \\            if frame is None:
    \\                break
    \\            req, payload = frame
    \\            rid = req.get("id", 0)
    \\            if not hmac.compare_digest(str(req.get("token") or ""), token):
    \\                send_frame(s, {"id": rid, "ok": False, "error": "unauthorized"})
    \\                continue
    \\            op = req.get("op", "")
    \\            try:
    \\                if op == "ping":
    \\                    send_frame(s, {"id": rid, "ok": True})
    \\                elif op == "upload_image_start":
    \\                    uid = str(req.get("upload_id") or "")
    \\                    total = int(req.get("total_bytes") or 0)
    \\                    fname = sanitize_filename(req.get("filename"))
    \\                    if not uid or total <= 0 or total > MAX_IMG:
    \\                        send_frame(s, {"id": rid, "ok": False, "error": "invalid_upload_params"})
    \\                        continue
    \\                    cdir = ensure_image_cache_dir()
    \\                    fd, tmp_path = tempfile.mkstemp(prefix=".part-", dir=cdir)
    \\                    os.chmod(tmp_path, 0o600)
    \\                    uploads[uid] = {"fh": os.fdopen(fd, "wb"), "tmp": tmp_path, "dir": cdir, "filename": fname, "expected": total, "written": 0, "head": bytearray()}
    \\                    send_frame(s, {"id": rid, "ok": True})
    \\                elif op == "upload_image_chunk":
    \\                    uid = str(req.get("upload_id") or "")
    \\                    st = uploads.get(uid)
    \\                    if not st:
    \\                        send_frame(s, {"id": rid, "ok": False, "error": "unknown_upload"})
    \\                        continue
    \\                    if st["written"] + len(payload) > MAX_IMG:
    \\                        try:
    \\                            st["fh"].close()
    \\                            os.unlink(st["tmp"])
    \\                        except OSError:
    \\                            pass
    \\                        uploads.pop(uid, None)
    \\                        send_frame(s, {"id": rid, "ok": False, "error": "image_too_large"})
    \\                        continue
    \\                    if len(st["head"]) < 16:
    \\                        st["head"].extend(payload[: 16 - len(st["head"])])
    \\                    st["fh"].write(payload)
    \\                    st["written"] += len(payload)
    \\                    send_frame(s, {"id": rid, "ok": True, "written": st["written"]})
    \\                elif op == "upload_image_abort":
    \\                    uid = str(req.get("upload_id") or "")
    \\                    st = uploads.pop(uid, None)
    \\                    if st:
    \\                        try:
    \\                            st["fh"].close()
    \\                        except Exception:
    \\                            pass
    \\                        try:
    \\                            os.unlink(st["tmp"])
    \\                        except OSError:
    \\                            pass
    \\                    send_frame(s, {"id": rid, "ok": True})
    \\                elif op == "upload_image_commit":
    \\                    uid = str(req.get("upload_id") or "")
    \\                    st = uploads.pop(uid, None)
    \\                    if not st:
    \\                        send_frame(s, {"id": rid, "ok": False, "error": "unknown_upload"})
    \\                        continue
    \\                    try:
    \\                        st["fh"].flush()
    \\                        st["fh"].close()
    \\                    except Exception:
    \\                        pass
    \\                    if st["written"] <= 0 or not detect_image_magic(bytes(st["head"])):
    \\                        try:
    \\                            os.unlink(st["tmp"])
    \\                        except OSError:
    \\                            pass
    \\                        send_frame(s, {"id": rid, "ok": False, "error": "invalid_image_data"})
    \\                        continue
    \\                    dst = os.path.join(st["dir"], st["filename"])
    \\                    if os.path.exists(dst):
    \\                        stem, ext = os.path.splitext(st["filename"])
    \\                        dst = os.path.join(st["dir"], f"{stem}-{int(time.time()*1000)%100000}{ext}")
    \\                    os.chmod(st["tmp"], 0o600)
    \\                    os.replace(st["tmp"], dst)
    \\                    prune_image_cache(st["dir"])
    \\                    send_frame(s, {"id": rid, "ok": True, "path": dst, "bytes": st["written"]})
    \\                elif op == "resolve_path":
    \\                    send_frame(s, {"id": rid, "ok": True, "path": os.path.realpath(expand(req.get("path")))})
    \\                elif op == "stat_file":
    \\                    p = expand(req.get("path"))
    \\                    if not os.path.exists(p):
    \\                        send_frame(s, {"id": rid, "ok": True, "exists": False, "is_dir": False, "size": 0, "mtime": 0.0})
    \\                    else:
    \\                        st = os.stat(p)
    \\                        send_frame(s, {"id": rid, "ok": True, "exists": True, "is_dir": stat.S_ISDIR(st.st_mode), "size": int(st.st_size), "mtime": float(st.st_mtime)})
    \\                elif op == "read_file":
    \\                    p = expand(req.get("path"))
    \\                    max_b = min(int(req.get("max_bytes") or 20971520), MAX_PAYLOAD)
    \\                    with open(p, "rb") as fh:
    \\                        data = fh.read(max_b + 1)
    \\                    if len(data) > max_b:
    \\                        send_frame(s, {"id": rid, "ok": False, "error": "file_too_large"})
    \\                    else:
    \\                        send_frame(s, {"id": rid, "ok": True, "bytes": len(data)}, data)
    \\                elif op == "list_dir":
    \\                    p = expand(req.get("path"))
    \\                    limit = max(1, min(int(req.get("limit") or 500), 2000))
    \\                    show_hidden = bool(req.get("show_hidden", True))
    \\                    items = []
    \\                    truncated = False
    \\                    with os.scandir(p) as it:
    \\                        for e in it:
    \\                            if not show_hidden and e.name.startswith("."):
    \\                                continue
    \\                            if len(items) >= limit:
    \\                                truncated = True
    \\                                break
    \\                            try:
    \\                                is_link = e.is_symlink()
    \\                                st = os.stat(e.path) if is_link else e.stat(follow_symlinks=False)
    \\                                items.append({"name": e.name, "full_path": e.path, "is_dir": stat.S_ISDIR(st.st_mode), "is_symlink": is_link, "size": int(st.st_size), "mtime": float(st.st_mtime)})
    \\                            except OSError:
    \\                                continue
    \\                    send_frame(s, {"id": rid, "ok": True, "entries": items, "truncated": truncated})
    \\                elif op == "search_files":
    \\                    root = os.path.realpath(expand(req.get("root")))
    \\                    q = str(req.get("query") or "").lower()
    \\                    limit = max(1, min(int(req.get("limit") or 200), 500))
    \\                    skip_dirs = {".git", "node_modules", ".build", "DerivedData", "target", ".next", "dist", "build", "__pycache__", ".venv", "venv"}
    \\                    matches = []
    \\                    for cur, dirs, files in os.walk(root):
    \\                        dirs[:] = [d for d in dirs if d not in skip_dirs]
    \\                        for fn in files:
    \\                            rel = os.path.relpath(os.path.join(cur, fn), root)
    \\                            if not q or q in rel.lower():
    \\                                matches.append(rel)
    \\                                if len(matches) >= limit:
    \\                                    break
    \\                        if len(matches) >= limit:
    \\                            break
    \\                    send_frame(s, {"id": rid, "ok": True, "paths": matches})
    \\                elif op == "write_file_atomic":
    \\                    target = expand(req.get("path"))
    \\                    expected = req.get("expected_mtime")
    \\                    mode = 0o644
    \\                    if os.path.exists(target):
    \\                        st = os.stat(target)
    \\                        mode = st.st_mode & 0o777
    \\                        if expected is not None and abs(st.st_mtime - float(expected)) > 1.0:
    \\                            send_frame(s, {"id": rid, "ok": True, "conflict": True, "remote_mtime": float(st.st_mtime)})
    \\                            continue
    \\                    parent = os.path.dirname(target) or "."
    \\                    os.makedirs(parent, exist_ok=True)
    \\                    fd, tmp = tempfile.mkstemp(prefix=".adeck-save-", dir=parent)
    \\                    try:
    \\                        with os.fdopen(fd, "wb") as fh:
    \\                            fh.write(payload)
    \\                        os.chmod(tmp, mode)
    \\                        os.replace(tmp, target)
    \\                        new_st = os.stat(target)
    \\                        send_frame(s, {"id": rid, "ok": True, "conflict": False, "new_mtime": float(new_st.st_mtime)})
    \\                    except Exception:
    \\                        try:
    \\                            os.unlink(tmp)
    \\                        except OSError:
    \\                            pass
    \\                        raise
    \\                elif op == "fs_mutate":
    \\                    action = str(req.get("action") or "")
    \\                    p = expand(req.get("path"))
    \\                    if action == "create_file":
    \\                        parent = os.path.dirname(p)
    \\                        if parent:
    \\                            os.makedirs(parent, exist_ok=True)
    \\                        with open(p, "ab"):
    \\                            pass
    \\                    elif action == "mkdir":
    \\                        os.makedirs(p, exist_ok=True)
    \\                    elif action == "rename":
    \\                        os.rename(p, expand(req.get("dest")))
    \\                    elif action == "remove":
    \\                        if os.path.islink(p) or os.path.isfile(p):
    \\                            os.unlink(p)
    \\                        elif os.path.isdir(p):
    \\                            shutil.rmtree(p)
    \\                    else:
    \\                        send_frame(s, {"id": rid, "ok": False, "error": "unsupported_action"})
    \\                        continue
    \\                    send_frame(s, {"id": rid, "ok": True})
    \\                elif op == "detect_agent_clis":
    \\                    home = os.path.expanduser("~")
    \\                    extra = [f"{home}/.local/bin", f"{home}/bin", "/opt/homebrew/bin", "/usr/local/bin", f"{home}/.opencode/bin", f"{home}/.npm-global/bin", f"{home}/.bun/bin", f"{home}/.cargo/bin"]
    \\                    nvm_root = os.path.join(home, ".nvm", "versions", "node")
    \\                    if os.path.isdir(nvm_root):
    \\                        try:
    \\                            for v in os.listdir(nvm_root):
    \\                                extra.append(os.path.join(nvm_root, v, "bin"))
    \\                        except OSError:
    \\                            pass
    \\                    search_path = os.environ.get("PATH", "") + ":" + ":".join(extra)
    \\                    requested = req.get("clis") or list(ALLOWED_AGENT_CLIS)
    \\                    found = [c for c in requested if c in ALLOWED_AGENT_CLIS and shutil.which(c, path=search_path)]
    \\                    send_frame(s, {"id": rid, "ok": True, "clis": found})
    \\                elif op == "detect_git_op":
    \\                    d = expand(req.get("git_dir"))
    \\                    res = {"id": rid, "ok": True, "kind": None}
    \\                    if os.path.isdir(os.path.join(d, "rebase-merge")):
    \\                        res["kind"] = "rebase-merge"
    \\                        for k, fn in (("current", "msgnum"), ("total", "end")):
    \\                            try:
    \\                                res[k] = int(open(os.path.join(d, "rebase-merge", fn)).read().strip())
    \\                            except Exception:
    \\                                pass
    \\                    elif os.path.isdir(os.path.join(d, "rebase-apply")):
    \\                        res["kind"] = "rebase-apply"
    \\                        for k, fn in (("current", "next"), ("total", "last")):
    \\                            try:
    \\                                res[k] = int(open(os.path.join(d, "rebase-apply", fn)).read().strip())
    \\                            except Exception:
    \\                                pass
    \\                    elif os.path.exists(os.path.join(d, "MERGE_HEAD")):
    \\                        res["kind"] = "merge"
    \\                    elif os.path.exists(os.path.join(d, "CHERRY_PICK_HEAD")):
    \\                        res["kind"] = "cherry-pick"
    \\                    elif os.path.exists(os.path.join(d, "REVERT_HEAD")):
    \\                        res["kind"] = "revert"
    \\                    send_frame(s, res)
    \\                elif op == "git":
    \\                    cwd = expand(req.get("cwd"))
    \\                    args = [str(a) for a in (req.get("args") or [])]
    \\                    sub = next((a for a in args if not a.startswith("-")), "")
    \\                    if sub not in ALLOWED_GIT_SUBCMDS:
    \\                        send_frame(s, {"id": rid, "ok": False, "error": f"git_subcommand_not_allowed:{sub}"})
    \\                        continue
    \\                    timeout = max(1.0, min(float(req.get("timeout") or 15.0), 60.0))
    \\                    run_kw = {"input": payload} if payload else {"stdin": subprocess.DEVNULL}
    \\                    proc = subprocess.run(["git", "-C", cwd] + args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout, shell=False, **run_kw)
    \\                    send_frame(s, {"id": rid, "ok": True, "exit_code": int(proc.returncode), "stderr": proc.stderr[:65536].decode("utf-8", errors="replace")}, proc.stdout[:MAX_PAYLOAD])
    \\                else:
    \\                    send_frame(s, {"id": rid, "ok": False, "error": f"unknown_op:{op}"})
    \\            except Exception as exc:
    \\                send_frame(s, {"id": rid, "ok": False, "error": str(exc)})
    \\    finally:
    \\        cleanup_uploads()
    \\        try:
    \\            s.close()
    \\        except OSError:
    \\            pass
    \\if __name__ == "__main__":
    \\    main()
    \\
;

/// Build the single remote command argument passed to `ssh -t ...` that
/// bootstraps OSC 133 + OSC 7 marks, optionally launches the ephemeral
/// token-authenticated reverse-SSH RPC helper, and exports Adeck environment
/// variables inside the remote interactive shell without touching disk permanently.
pub fn buildBootstrapCommand(alloc: Allocator, env: BootstrapEnv) ![]const u8 {
    const encoder = std.base64.standard.Encoder;
    const sh_b64 = try alloc.alloc(u8, encoder.calcSize(sh_marks_script.len));
    _ = encoder.encode(sh_b64, sh_marks_script);
    const fish_b64 = try alloc.alloc(u8, encoder.calcSize(fish_marks_script.len));
    _ = encoder.encode(fish_b64, fish_marks_script);

    var exports: std.ArrayList(u8) = .empty;
    if (env.surface_id) |v| if (isSafeToken(v)) {
        try exports.appendSlice(alloc, "export ADECK_SURFACE_ID=");
        try exports.appendSlice(alloc, v);
        try exports.appendSlice(alloc, "; ");
    };
    if (env.host_id) |v| if (isSafeToken(v)) {
        try exports.appendSlice(alloc, "export ADECK_SSH_HOST_ID=");
        try exports.appendSlice(alloc, v);
        try exports.appendSlice(alloc, "; ");
    };
    if (env.host_name) |v| if (isSafeToken(v)) {
        try exports.appendSlice(alloc, "export ADECK_SSH_HOST_NAME=");
        try exports.appendSlice(alloc, v);
        try exports.appendSlice(alloc, "; ");
    };
    if (env.remote_socket) |v| if (isSafeToken(v)) {
        try exports.appendSlice(alloc, "export ADECK_HOOK_SOCKET_PATH=");
        try exports.appendSlice(alloc, v);
        try exports.appendSlice(alloc, "; ");
    };

    var rpc_launch: []const u8 = "";
    if (env.rpc_remote_socket) |rpc_sock| {
        if (isSafeToken(rpc_sock)) {
            const rpc_b64 = try alloc.alloc(u8, encoder.calcSize(remote_rpc_helper_py.len));
            _ = encoder.encode(rpc_b64, remote_rpc_helper_py);
            // Keep `</dev/null` on `printf`, never on `python3` (which reads the
            // base64-encoded helper from stdin). Decoding inside Python also avoids
            // GNU `base64 -d` vs BSD `base64 -D` incompatibilities on remote hosts.
            rpc_launch = try std.fmt.allocPrint(
                alloc,
                "if command -v python3 >/dev/null 2>&1; then (printf %s {s} </dev/null | python3 -c \"import base64,sys; exec(base64.b64decode(sys.stdin.read()))\" {s} >/dev/null 2>&1 &); fi; ",
                .{ rpc_b64, rpc_sock },
            );
        }
    }

    var cd_prefix: []const u8 = "";
    if (env.initial_remote_dir) |dir| {
        if (dir.path.len > 0) {
            const dir_b64 = try alloc.alloc(u8, encoder.calcSize(dir.path.len));
            _ = encoder.encode(dir_b64, dir.path);
            if (dir.home_relative) {
                cd_prefix = try std.fmt.allocPrint(
                    alloc,
                    "D=\"$(printf %s {s} | (base64 -d 2>/dev/null || base64 -D 2>/dev/null))\"; [ -n \"$D\" ] && cd -- \"$HOME/$D\" 2>/dev/null; ",
                    .{dir_b64},
                );
            } else {
                cd_prefix = try std.fmt.allocPrint(
                    alloc,
                    "D=\"$(printf %s {s} | (base64 -d 2>/dev/null || base64 -D 2>/dev/null))\"; [ -n \"$D\" ] && cd -- \"$D\" 2>/dev/null; ",
                    .{dir_b64},
                );
            }
        }
    }

    // Three plain words (`sh -c '...'`) parse identically under POSIX sh, bash,
    // zsh, fish, csh, and tcsh login shells.
    return std.fmt.allocPrint(
        alloc,
        "sh -c '{s}{s}{s}export ADECK_REMOTE=1; M={s}; F={s}; S=\"${{SHELL:-/bin/sh}}\"; N=\"${{S##*/}}\"; A=; Z=; [ \"$N\" = fish ] && M=\"$F\"; case \"$N\" in bash|zsh|fish) if T=\"$(mktemp -d /tmp/adeck-m.XXXXXX 2>/dev/null)\"; then printf %s \"$M\" | base64 -d > \"$T/.zshenv\" 2>/dev/null; if [ -s \"$T/.zshenv\" ]; then export ADECK_MARKS_DIR=\"$T\"; A=\"--rcfile $T/.zshenv\"; [ \"$N\" = fish ] && A=\"-C \\\"source $T/.zshenv\\\"\"; [ \"$N\" = zsh ] && {{ A=; Z=\"[ -z \\\"\\$ZDOTDIR\\\" ] || export ADECK_ZSH_ZDOTDIR=\\\"\\$ZDOTDIR\\\"; export ZDOTDIR=$T;\"; }}; else rm -f \"$T/.zshenv\"; rmdir \"$T\"; fi; fi ;; esac; case \"$N\" in bash|zsh|sh|dash|ksh|ash) exec \"$S\" -l -c \"$Z exec \\\"$S\\\" $A -i\" ;; fish) exec \"$S\" -l -c \"exec \\\"$S\\\" $A -i\" ;; *) exec \"$S\" -l ;; esac'",
        .{ exports.items, rpc_launch, cd_prefix, sh_b64, fish_b64 },
    );
}

/// Generate a unique short remote Unix socket path (`/tmp/adeck-rc-<12hex>.sock`)
/// for the reverse-SSH (`-R`) token-authenticated RPC channel.
pub fn mintRemoteRpcSocketPath(alloc: Allocator) ?[]const u8 {
    if (builtin.os.tag == .windows) return null;
    var rand_bytes: [6]u8 = undefined;
    std.Io.random(global.io(), &rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    return std.fmt.allocPrint(alloc, "/tmp/adeck-rc-{s}.sock", .{hex}) catch null;
}

/// Information about a minted ControlMaster socket directory under `/tmp`.
pub const MintedControlSocket = struct {
    dir: []const u8,
    socket: []const u8,
};

/// Compute the deterministic host-scoped ControlMaster socket path for
/// `(uid, host_key)`: `/tmp/adeck-ssh-<uid>/<16hex-sha256>`.
///
/// Sharing one `ControlPersist=60` `[mux]` master per host across tabs and
/// splits lets OpenSSH fork a detached `PPID=1` daemon (resilient to per-app
/// VPN/NetworkExtension resets) and lets cloned/additional tabs to the same
/// host connect instantly with zero extra password/2FA prompts.
pub fn hostControlSocketPath(alloc: Allocator, uid: u32, host_key: []const u8) ?MintedControlSocket {
    if (host_key.len == 0) return null;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(host_key, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8], .lower);
    const dir = std.fmt.allocPrint(alloc, "/tmp/adeck-ssh-{d}", .{uid}) catch return null;
    const socket = std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, hex }) catch return null;
    return .{ .dir = dir, .socket = socket };
}

/// Ensure the private `0700` per-user `/tmp/adeck-ssh-<uid>` directory exists,
/// is not a symlink, is owned by `getuid()`, and has no group/other permissions,
/// then return the deterministic host-scoped ControlMaster socket path.
pub fn hostControlSocket(alloc: Allocator, host_key: []const u8) ?MintedControlSocket {
    if (builtin.os.tag == .windows) return null;
    const uid = std.c.getuid();
    const paths = hostControlSocketPath(alloc, uid, host_key) orelse return null;
    const dir_z = alloc.dupeSentinel(u8, paths.dir, 0) catch return null;
    _ = std.c.mkdir(dir_z.ptr, 0o700);
    var st: std.c.Stat = undefined;
    if (std.c.fstatat(std.c.AT.FDCWD, dir_z.ptr, &st, std.c.AT.SYMLINK_NOFOLLOW) != 0) {
        log.warn("failed to lstat control socket dir {s}", .{paths.dir});
        return null;
    }
    if ((st.mode & std.c.S.IFMT) != std.c.S.IFDIR or st.uid != uid or (st.mode & 0o077) != 0) {
        log.warn("refusing unsafe control socket dir {s}", .{paths.dir});
        return null;
    }
    return paths;
}

/// Create a private `0700` directory under `/tmp` with a short socket path
/// (`~26` bytes, safely under macOS's 104-byte `sun_path` limit).
pub fn mintControlSocket(alloc: Allocator) ?MintedControlSocket {
    if (builtin.os.tag == .windows) return null;
    var rand_bytes: [6]u8 = undefined;
    std.Io.random(global.io(), &rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);

    const dir = std.fmt.allocPrint(alloc, "/tmp/adeck-ssh-{s}", .{hex}) catch return null;
    const dir_z = alloc.dupeSentinel(u8, dir, 0) catch return null;
    if (std.c.mkdir(dir_z.ptr, 0o700) != 0) {
        log.warn("failed to create control socket dir {s}", .{dir});
        return null;
    }
    const socket = std.fmt.allocPrint(alloc, "{s}/s", .{dir}) catch return null;
    return .{ .dir = dir, .socket = socket };
}

/// Unlink a stale Unix socket file (leaving its parent directory intact for
/// other hosts sharing `/tmp/adeck-ssh-<uid>`).
pub fn unlinkControlSocket(socket: []const u8) void {
    if (builtin.os.tag == .windows) return;
    var sock_buf: [128:0]u8 = undefined;
    if (socket.len < sock_buf.len) {
        @memcpy(sock_buf[0..socket.len], socket);
        sock_buf[socket.len] = 0;
        _ = std.c.unlink(&sock_buf);
    }
}

/// Exponential backoff delay (seconds) for SSH auto-reconnect attempts (1-based).
pub fn reconnectBackoffSeconds(attempt: usize) u32 {
    const table = [_]u32{ 2, 4, 8, 15, 30 };
    if (attempt == 0) return table[0];
    const idx = @min(attempt - 1, table.len - 1);
    return table[idx];
}

/// Returns true when an established interactive SSH session dropped with
/// OpenSSH's transport error exit status (`255`) and should enter the
/// auto-reconnect countdown. Immediate startup failures (<3s) and normal
/// user exits (!= 255) never trigger auto-reconnect.
pub fn shouldAutoReconnect(
    can_bootstrap: bool,
    stdin_is_tty: bool,
    exit_code: u8,
    session_duration_secs: i64,
    disabled: bool,
) bool {
    if (disabled) return false;
    if (!can_bootstrap or !stdin_is_tty) return false;
    if (exit_code != 255) return false;
    return session_duration_secs >= 3;
}

pub fn cleanupControlSocket(dir: []const u8, socket: []const u8) void {
    if (builtin.os.tag == .windows) return;
    unlinkControlSocket(socket);
    var dir_buf: [128:0]u8 = undefined;
    if (dir.len < dir_buf.len) {
        @memcpy(dir_buf[0..dir.len], dir);
        dir_buf[dir.len] = 0;
        _ = std.c.rmdir(&dir_buf);
    }
}

/// Entry read from `~/Library/Application Support/AdeckHUD/remote-hook-hosts.json`
/// telling `+ssh` to piggyback `-R <remote_socket>:<local_socket>` for this host.
pub const HookHostEntry = struct {
    host_id: []const u8,
    host_name: []const u8,
    remote_socket: []const u8,
};

/// Look up whether `alias` or `host_key` has remote hooks enabled in the local
/// host index file written by `RemoteManager`.
pub fn lookupEnabledHookHost(
    alloc: Allocator,
    home: ?[]const u8,
    alias: []const u8,
    host_key: []const u8,
    local_hook_sock: ?[]const u8,
) ?HookHostEntry {
    const home_dir = home orelse return null;
    const is_debug = if (local_hook_sock) |sock|
        std.mem.endsWith(u8, std.mem.trim(u8, sock, " \t\r\n"), "-debug.sock")
    else
        false;
    const filename = if (is_debug) "remote-hook-hosts-debug.json" else "remote-hook-hosts.json";
    const path = std.fmt.allocPrint(
        alloc,
        "{s}/Library/Application Support/AdeckHUD/{s}",
        .{ home_dir, filename },
    ) catch return null;

    const data = std.Io.Dir.cwd().readFileAlloc(global.io(), path, alloc, .limited(256 * 1024)) catch return null;

    const Item = struct {
        host_id: []const u8 = "",
        host_name: []const u8 = "",
        alias: []const u8 = "",
        host_key: []const u8 = "",
        remote_socket: []const u8 = "",
    };
    const parsed = std.json.parseFromSlice([]const Item, alloc, data, .{
        .ignore_unknown_fields = true,
    }) catch return null;

    for (parsed.value) |item| {
        const alias_match = alias.len > 0 and item.alias.len > 0 and std.ascii.eqlIgnoreCase(alias, item.alias);
        const key_match = host_key.len > 0 and item.host_key.len > 0 and std.ascii.eqlIgnoreCase(host_key, item.host_key);
        if ((alias_match or key_match) and isSafeToken(item.remote_socket)) {
            return .{
                .host_id = item.host_id,
                .host_name = item.host_name,
                .remote_socket = item.remote_socket,
            };
        }
    }
    return null;
}

/// Write a `0600` metadata JSON file so the macOS app can discover the resolved
/// SSH host and live ControlPath socket for this surface without re-probing.
pub fn writeSessionMetadata(
    alloc: Allocator,
    tmpdir: []const u8,
    surface_id: ?[]const u8,
    cfg: ResolvedSshConfig,
    host_key: []const u8,
    control_path: ?[]const u8,
    control_owned: bool,
    remote_socket: ?[]const u8,
    rpc_channel: bool,
) ?[]const u8 {
    if (builtin.os.tag == .windows) return null;
    const id_part = if (surface_id) |sid|
        if (isSafeToken(sid)) sid else null
    else
        null;
    const pid = std.c.getpid();
    const meta_path = if (id_part) |sid|
        std.fmt.allocPrint(alloc, "{s}/adeck-ssh-{s}.meta", .{ tmpdir, sid }) catch return null
    else
        std.fmt.allocPrint(alloc, "{s}/adeck-ssh-pid-{d}.meta", .{ tmpdir, pid }) catch return null;

    const Payload = struct {
        version: u8 = 1,
        alias: []const u8,
        user: []const u8,
        hostname: []const u8,
        port: u16,
        host_key: []const u8,
        control_path: ?[]const u8,
        control_owned: bool,
        surface_id: ?[]const u8,
        remote_socket: ?[]const u8,
        rpc_channel: bool,
        local_pid: i32,
    };
    const payload: Payload = .{
        .alias = cfg.alias,
        .user = cfg.user,
        .hostname = cfg.hostname,
        .port = cfg.portNumber(),
        .host_key = host_key,
        .control_path = control_path,
        .control_owned = control_owned,
        .surface_id = surface_id,
        .remote_socket = remote_socket,
        .rpc_channel = rpc_channel,
        .local_pid = pid,
    };

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    std.json.Stringify.value(payload, .{}, &out.writer) catch return null;
    const bytes = out.written();

    const tmp_path = std.fmt.allocPrint(alloc, "{s}.tmp.{d}", .{ meta_path, pid }) catch return null;
    const tmp_z = alloc.dupeSentinel(u8, tmp_path, 0) catch return null;
    const meta_z = alloc.dupeSentinel(u8, meta_path, 0) catch return null;

    const fd = std.c.open(tmp_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return null;
    var written: usize = 0;
    while (written < bytes.len) {
        const n = std.c.write(fd, bytes[written..].ptr, bytes.len - written);
        if (n <= 0) {
            _ = std.c.close(fd);
            _ = std.c.unlink(tmp_z.ptr);
            return null;
        }
        written += @intCast(n);
    }
    _ = std.c.close(fd);
    if (std.c.rename(tmp_z.ptr, meta_z.ptr) != 0) {
        _ = std.c.unlink(tmp_z.ptr);
        return null;
    }
    return meta_path;
}

pub fn removeSessionMetadata(meta_path: []const u8) void {
    if (builtin.os.tag == .windows) return;
    var buf: [512:0]u8 = undefined;
    if (meta_path.len < buf.len) {
        @memcpy(buf[0..meta_path.len], meta_path);
        buf[meta_path.len] = 0;
        _ = std.c.unlink(&buf);
    }
}

test "scanArgs: interactive vs remote command vs blocking flags" {
    const testing = std.testing;

    const plain = scanArgs(&.{ "-p", "2222", "alice@devbox" });
    try testing.expectEqual(@as(?usize, 2), plain.dest_index);
    try testing.expect(!plain.has_remote_cmd);
    try testing.expect(!plain.blocked);

    const with_cmd = scanArgs(&.{ "alice@devbox", "uname", "-a" });
    try testing.expectEqual(@as(?usize, 0), with_cmd.dest_index);
    try testing.expect(with_cmd.has_remote_cmd);

    const clustered = scanArgs(&.{ "-vp", "2222", "-i~/.ssh/key", "devbox" });
    try testing.expectEqual(@as(?usize, 3), clustered.dest_index);
    try testing.expect(!clustered.has_remote_cmd);
    try testing.expect(!clustered.blocked);

    const no_tty = scanArgs(&.{ "-N", "-L", "8080:localhost:80", "devbox" });
    try testing.expect(no_tty.blocked);

    const tag_opt = scanArgs(&.{ "-P", "mytag", "devbox" });
    try testing.expectEqual(@as(?usize, 2), tag_opt.dest_index);
    try testing.expect(!tag_opt.has_remote_cmd);
}

test "canInjectBootstrap: fails closed for non-interactive invocations" {
    const testing = std.testing;
    const interactive_cfg = ResolvedSshConfig.parse(
        "host devbox\nuser alice\nhostname 10.0.0.5\nport 22\ncontrolpath none\nbatchmode no\nrequesttty auto\n",
    );
    const plain = scanArgs(&.{"devbox"});
    try testing.expect(canInjectBootstrap(plain, interactive_cfg, true));
    try testing.expect(!canInjectBootstrap(plain, interactive_cfg, false));

    const batch_cfg = ResolvedSshConfig.parse("user alice\nhostname 10.0.0.5\nbatchmode yes\n");
    try testing.expect(!canInjectBootstrap(plain, batch_cfg, true));

    const remote_cmd_cfg = ResolvedSshConfig.parse("user alice\nhostname 10.0.0.5\nremotecommand tmux attach\n");
    try testing.expect(!canInjectBootstrap(plain, remote_cmd_cfg, true));

    const cmd_scan = scanArgs(&.{ "devbox", "ls" });
    try testing.expect(!canInjectBootstrap(cmd_scan, interactive_cfg, true));
    try testing.expect(canInjectBootstrapWithRemoteDir(cmd_scan, interactive_cfg, true, true));
    try testing.expect(!canInjectBootstrapWithRemoteDir(cmd_scan, batch_cfg, true, true));
    try testing.expect(!canInjectBootstrapWithRemoteDir(cmd_scan, remote_cmd_cfg, true, true));
}

test "resolveControlMasterPolicy: defaults to ephemeral mint and respects user config" {
    const testing = std.testing;

    const default_cfg = ResolvedSshConfig.parse(
        "host devbox\nuser alice\nhostname 10.0.0.5\nport 22\ncontrolpath none\ncontrolmaster no-default\n",
    );
    try testing.expectEqual(ControlMasterPolicy.mint_ephemeral, resolveControlMasterPolicy(default_cfg, false));
    try testing.expectEqual(ControlMasterPolicy.disabled, resolveControlMasterPolicy(default_cfg, true));

    const user_ctl_cfg = ResolvedSshConfig.parse(
        "host devbox\nuser alice\nhostname 10.0.0.5\ncontrolpath /tmp/my-cm.sock\ncontrolmaster auto\n",
    );
    switch (resolveControlMasterPolicy(user_ctl_cfg, false)) {
        .reuse_user => |p| try testing.expectEqualStrings("/tmp/my-cm.sock", p),
        else => return error.TestUnexpectedResult,
    }

    const disabled_cfg = ResolvedSshConfig.parse(
        "host devbox\nuser alice\nhostname 10.0.0.5\ncontrolpath /tmp/my-cm.sock\ncontrolmaster no\n",
    );
    try testing.expectEqual(ControlMasterPolicy.disabled, resolveControlMasterPolicy(disabled_cfg, false));
}

test "hostControlSocketPath: deterministic short path isolated by uid and host_key" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const a1 = hostControlSocketPath(alloc, 501, "alice@10.0.0.5") orelse return error.TestUnexpectedResult;
    const a2 = hostControlSocketPath(alloc, 501, "alice@10.0.0.5") orelse return error.TestUnexpectedResult;
    const b = hostControlSocketPath(alloc, 501, "bob@10.0.0.5") orelse return error.TestUnexpectedResult;

    try testing.expectEqualStrings("/tmp/adeck-ssh-501", a1.dir);
    try testing.expectEqualStrings(a1.socket, a2.socket);
    try testing.expect(!std.mem.eql(u8, a1.socket, b.socket));
    // Must stay well below macOS sockaddr_un.sun_path 104-byte limit.
    try testing.expect(a1.socket.len < 64);
    try testing.expect(hostControlSocketPath(alloc, 501, "") == null);
}

test "shouldAutoReconnect and reconnectBackoffSeconds: only reconnect established exit-255 sessions" {
    const testing = std.testing;
    try testing.expect(shouldAutoReconnect(true, true, 255, 10, false));
    try testing.expect(!shouldAutoReconnect(true, true, 255, 1, false));
    try testing.expect(!shouldAutoReconnect(true, true, 0, 60, false));
    try testing.expect(!shouldAutoReconnect(true, true, 130, 60, false));
    try testing.expect(!shouldAutoReconnect(false, true, 255, 60, false));
    try testing.expect(!shouldAutoReconnect(true, false, 255, 60, false));
    try testing.expect(!shouldAutoReconnect(true, true, 255, 60, true));

    try testing.expectEqual(@as(u32, 2), reconnectBackoffSeconds(1));
    try testing.expectEqual(@as(u32, 4), reconnectBackoffSeconds(2));
    try testing.expectEqual(@as(u32, 8), reconnectBackoffSeconds(3));
    try testing.expectEqual(@as(u32, 15), reconnectBackoffSeconds(4));
    try testing.expectEqual(@as(u32, 30), reconnectBackoffSeconds(5));
    try testing.expectEqual(@as(u32, 30), reconnectBackoffSeconds(99));
}

test "parseGeneratedRemoteCdCommand: parses valid generated cd and rejects arbitrary commands" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const abs = parseGeneratedRemoteCdCommand(
        alloc,
        "cd -- '/srv/projects/my app' 2>/dev/null; exec \"$SHELL\" -l",
    ) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/srv/projects/my app", abs.path);
    try testing.expect(!abs.home_relative);

    const quoted = parseGeneratedRemoteCdCommand(
        alloc,
        "cd -- '/srv/it'\\''s dir' 2>/dev/null; exec \"$SHELL\" -l",
    ) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/srv/it's dir", quoted.path);
    try testing.expect(!quoted.home_relative);

    const home_rel = parseGeneratedRemoteCdCommand(
        alloc,
        "cd -- \"$HOME\"/'Projects/Works' 2>/dev/null; exec \"$SHELL\" -l",
    ) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("Projects/Works", home_rel.path);
    try testing.expect(home_rel.home_relative);

    // Non-generated or injected commands must fail closed.
    try testing.expect(parseGeneratedRemoteCdCommand(alloc, "ls -la") == null);
    try testing.expect(parseGeneratedRemoteCdCommand(alloc, "cd -- /tmp; id 2>/dev/null; exec \"$SHELL\" -l") == null);
    try testing.expect(parseGeneratedRemoteCdCommand(alloc, "cd -- '/tmp' && id 2>/dev/null; exec \"$SHELL\" -l") == null);
    try testing.expect(parseGeneratedRemoteCdCommand(alloc, "cd -- 'relative/path' 2>/dev/null; exec \"$SHELL\" -l") == null);
    try testing.expect(parseGeneratedRemoteCdCommand(alloc, "cd -- '/tmp/a\nb' 2>/dev/null; exec \"$SHELL\" -l") == null);
}

test "buildBootstrapCommand: embeds safe env exports, remote cd, and base64 scripts" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const cmd = try buildBootstrapCommand(arena.allocator(), .{
        .surface_id = "1234-ABCD",
        .host_id = "alice@devbox",
        .host_name = "devbox",
        .remote_socket = "/tmp/adeck-hook-1000.sock",
        .rpc_remote_socket = "/tmp/adeck-rc-deadbeef1234.sock",
        .initial_remote_dir = .{ .path = "/srv/it's dir", .home_relative = false },
    });
    try testing.expect(std.mem.startsWith(u8, cmd, "sh -c '"));
    try testing.expect(std.mem.indexOf(u8, cmd, "export ADECK_SURFACE_ID=1234-ABCD;") != null);
    try testing.expect(std.mem.indexOf(u8, cmd, "export ADECK_HOOK_SOCKET_PATH=/tmp/adeck-hook-1000.sock;") != null);
    try testing.expect(std.mem.indexOf(u8, cmd, "</dev/null | python3 -c \"import base64,sys; exec(base64.b64decode(sys.stdin.read()))\" /tmp/adeck-rc-deadbeef1234.sock >/dev/null 2>&1 &") != null);
    try testing.expect(std.mem.indexOf(u8, cmd, "/tmp/adeck-rc-deadbeef1234.sock >/dev/null 2>&1 </dev/null") == null);
    try testing.expect(std.mem.indexOf(u8, cmd, "cd -- \"$D\" 2>/dev/null;") != null);
    // Ensure the single-quoted `sh -c '...'` payload contains no stray single quotes.
    const inner = cmd["sh -c '".len .. cmd.len - 1];
    try testing.expect(std.mem.indexOfScalar(u8, inner, '\'') == null);

    const home_cmd = try buildBootstrapCommand(arena.allocator(), .{
        .initial_remote_dir = .{ .path = "Projects/demo", .home_relative = true },
    });
    try testing.expect(std.mem.indexOf(u8, home_cmd, "cd -- \"$HOME/$D\" 2>/dev/null;") != null);

    // Unsafe values with quotes/spaces are dropped instead of breaking shell syntax.
    const unsafe = try buildBootstrapCommand(arena.allocator(), .{
        .surface_id = "bad'value",
        .host_id = "bad value",
        .rpc_remote_socket = "/tmp/bad;rm -rf.sock",
    });
    try testing.expect(std.mem.indexOf(u8, unsafe, "ADECK_SURFACE_ID") == null);
    try testing.expect(std.mem.indexOf(u8, unsafe, "ADECK_SSH_HOST_ID") == null);
    try testing.expect(std.mem.indexOf(u8, unsafe, "python3 -c") == null);
}
