/// Canonical zero-install, stdlib-only Python 3 remote RPC helper launched over
/// a reverse-SSH (`-R`) Unix Domain Socket.
///
/// Security model:
/// - Connects outbound ONCE to the `-R` forwarded Unix socket and exits cleanly
///   on EOF when the SSH session ends (zero remote zombies).
/// - Receives a 256-bit `session_token` strictly over the `LOCAL_PEERPID` /
///   `SO_PEERCRED`-verified stream and validates every request with
///   `hmac.compare_digest`.
/// - Exposes ONLY an allowlist of image/file/git RPCs — never arbitrary shell execution.
pub const REMOTE_SSH_HELPER_PY: &str = r#"
import hmac, json, os, shutil, socket, stat, struct, subprocess, sys, tempfile, time

MAX_HDR = 262144
MAX_PAYLOAD = 26214400
MAX_IMG = 20971520
MAX_RETAINED_IMGS = 50
IMG_TTL_SECS = 86400
VALID_EXTS = {"png", "jpg", "jpeg", "gif", "webp", "bmp", "tif", "tiff", "heic", "heif", "avif"}
ALLOWED_GIT_SUBCMDS = {
    "status", "diff", "log", "rev-parse", "branch", "show", "ls-files",
    "check-ignore", "add", "restore", "reset", "commit", "stash", "fetch",
    "pull", "push", "checkout", "switch", "merge", "rebase", "rev-list",
    "symbolic-ref", "config", "tag", "blame", "remote", "cherry-pick", "revert",
}
ALLOWED_AGENT_CLIS = {
    "claude", "codex", "cursor-agent", "agent", "gemini", "agy", "opencode",
    "copilot", "kimi", "kiro", "kiro-cli", "qodercli", "traecli", "traex",
    "hermes", "pi",
}

def recv_exact(sock, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)

def recv_frame(sock):
    raw_len = recv_exact(sock, 4)
    if raw_len is None:
        return None
    (hlen,) = struct.unpack("!I", raw_len)
    if hlen == 0 or hlen > MAX_HDR:
        raise ValueError("invalid header length")
    hraw = recv_exact(sock, hlen)
    if hraw is None:
        return None
    hdr = json.loads(hraw.decode("utf-8"))
    plen = int(hdr.get("payload_bytes", 0) or 0)
    if plen < 0 or plen > MAX_PAYLOAD:
        raise ValueError("invalid payload length")
    payload = recv_exact(sock, plen) if plen > 0 else b""
    if payload is None:
        return None
    return hdr, payload

def send_frame(sock, hdr, payload=b""):
    if payload:
        hdr["payload_bytes"] = len(payload)
    hraw = json.dumps(hdr, separators=(",", ":")).encode("utf-8")
    sock.sendall(struct.pack("!I", len(hraw)) + hraw + payload)

def detect_image_magic(b):
    if len(b) < 12:
        return False
    if b.startswith(b"\x89PNG\r\n\x1a\n"):
        return True
    if b[:3] == b"\xff\xd8\xff":
        return True
    if b[:6] in (b"GIF87a", b"GIF89a"):
        return True
    if b[:4] == b"RIFF" and b[8:12] == b"WEBP":
        return True
    if b[:2] == b"BM":
        return True
    if b[:4] in (b"II*\x00", b"MM\x00*"):
        return True
    if b[4:8] == b"ftyp" and b[8:12].lower() in (b"heic", b"heix", b"hevc", b"hevx", b"mif1", b"msf1", b"avif", b"avis"):
        return True
    return False

def ensure_image_cache_dir():
    xdg = os.environ.get("XDG_CACHE_HOME", "").strip()
    base = xdg if xdg else os.path.join(os.path.expanduser("~"), ".cache")
    primary = os.path.join(base, "adeck", "pasted-images")
    try:
        os.makedirs(primary, mode=0o700, exist_ok=True)
        os.chmod(primary, 0o700)
        return primary
    except OSError:
        fb = f"/tmp/adeck-images-{os.getuid()}"
        os.makedirs(fb, mode=0o700, exist_ok=True)
        st = os.lstat(fb)
        if stat.S_ISLNK(st.st_mode) or st.st_uid != os.getuid():
            raise PermissionError("unsafe fallback image cache dir")
        os.chmod(fb, 0o700)
        return fb

def prune_image_cache(cache_dir):
    try:
        now = time.time()
        entries = []
        with os.scandir(cache_dir) as it:
            for e in it:
                if e.name.startswith(".") or not e.is_file(follow_symlinks=False):
                    continue
                try:
                    mt = e.stat(follow_symlinks=False).st_mtime
                except OSError:
                    continue
                if now - mt > IMG_TTL_SECS:
                    try:
                        os.unlink(e.path)
                    except OSError:
                        pass
                else:
                    entries.append((mt, e.path))
        if len(entries) > MAX_RETAINED_IMGS:
            entries.sort(key=lambda x: x[0])
            for _, p in entries[: len(entries) - MAX_RETAINED_IMGS]:
                try:
                    os.unlink(p)
                except OSError:
                    pass
    except OSError:
        pass

def sanitize_filename(name):
    base = os.path.basename(str(name or ""))
    clean = "".join(c for c in base if c.isalnum() or c in "._-")
    if not clean or clean.startswith("."):
        clean = f"pasted-{int(time.time())}.png"
    parts = clean.rsplit(".", 1)
    ext = parts[1].lower() if len(parts) == 2 and parts[1].lower() in VALID_EXTS else "png"
    stem = parts[0][:64] if parts[0] else f"pasted-{int(time.time())}"
    return f"{stem}.{ext}"

def expand(p):
    return os.path.expanduser(str(p or ""))

def main():
    if len(sys.argv) < 2:
        return
    try:
        os.setsid()
    except OSError:
        pass
    sock_path = sys.argv[1]
    os.umask(0o077)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    connected = False
    for _ in range(40):
        try:
            s.connect(sock_path)
            connected = True
            break
        except OSError:
            time.sleep(0.1)
    if not connected:
        return

    uploads = {}
    def cleanup_uploads():
        for st in list(uploads.values()):
            try:
                st["fh"].close()
            except Exception:
                pass
            try:
                os.unlink(st["tmp"])
            except OSError:
                pass
        uploads.clear()

    try:
        first = recv_frame(s)
        if first is None:
            return
        hdr, _ = first
        if hdr.get("op") != "hello":
            return
        token = str(hdr.get("token") or "")
        if len(token) < 32:
            send_frame(s, {"id": hdr.get("id", 0), "ok": False, "error": "invalid_token"})
            return
        cache_dir = ensure_image_cache_dir()
        send_frame(s, {
            "id": hdr.get("id", 0),
            "ok": True,
            "v": 1,
            "uid": os.getuid(),
            "home": os.path.expanduser("~"),
            "cache_dir": cache_dir,
        })

        while True:
            frame = recv_frame(s)
            if frame is None:
                break
            req, payload = frame
            rid = req.get("id", 0)
            req_tok = str(req.get("token") or "")
            if not hmac.compare_digest(req_tok, token):
                send_frame(s, {"id": rid, "ok": False, "error": "unauthorized"})
                continue
            op = req.get("op", "")
            try:
                if op == "ping":
                    send_frame(s, {"id": rid, "ok": True})
                elif op == "upload_image_start":
                    uid = str(req.get("upload_id") or "")
                    total = int(req.get("total_bytes") or 0)
                    fname = sanitize_filename(req.get("filename"))
                    if not uid or total <= 0 or total > MAX_IMG:
                        send_frame(s, {"id": rid, "ok": False, "error": "invalid_upload_params"})
                        continue
                    cdir = ensure_image_cache_dir()
                    fd, tmp_path = tempfile.mkstemp(prefix=".part-", dir=cdir)
                    os.chmod(tmp_path, 0o600)
                    uploads[uid] = {
                        "fh": os.fdopen(fd, "wb"),
                        "tmp": tmp_path,
                        "dir": cdir,
                        "filename": fname,
                        "expected": total,
                        "written": 0,
                        "head": bytearray(),
                    }
                    send_frame(s, {"id": rid, "ok": True})
                elif op == "upload_image_chunk":
                    uid = str(req.get("upload_id") or "")
                    st = uploads.get(uid)
                    if not st:
                        send_frame(s, {"id": rid, "ok": False, "error": "unknown_upload"})
                        continue
                    if st["written"] + len(payload) > MAX_IMG:
                        try:
                            st["fh"].close()
                            os.unlink(st["tmp"])
                        except OSError:
                            pass
                        uploads.pop(uid, None)
                        send_frame(s, {"id": rid, "ok": False, "error": "image_too_large"})
                        continue
                    if len(st["head"]) < 16:
                        need = 16 - len(st["head"])
                        st["head"].extend(payload[:need])
                    st["fh"].write(payload)
                    st["written"] += len(payload)
                    send_frame(s, {"id": rid, "ok": True, "written": st["written"]})
                elif op == "upload_image_abort":
                    uid = str(req.get("upload_id") or "")
                    st = uploads.pop(uid, None)
                    if st:
                        try:
                            st["fh"].close()
                        except Exception:
                            pass
                        try:
                            os.unlink(st["tmp"])
                        except OSError:
                            pass
                    send_frame(s, {"id": rid, "ok": True})
                elif op == "upload_image_commit":
                    uid = str(req.get("upload_id") or "")
                    st = uploads.pop(uid, None)
                    if not st:
                        send_frame(s, {"id": rid, "ok": False, "error": "unknown_upload"})
                        continue
                    try:
                        st["fh"].flush()
                        st["fh"].close()
                    except Exception:
                        pass
                    if st["written"] <= 0 or not detect_image_magic(bytes(st["head"])):
                        try:
                            os.unlink(st["tmp"])
                        except OSError:
                            pass
                        send_frame(s, {"id": rid, "ok": False, "error": "invalid_image_data"})
                        continue
                    dst = os.path.join(st["dir"], st["filename"])
                    if os.path.exists(dst):
                        stem, ext = os.path.splitext(st["filename"])
                        dst = os.path.join(st["dir"], f"{stem}-{int(time.time()*1000)%100000}{ext}")
                    os.chmod(st["tmp"], 0o600)
                    os.replace(st["tmp"], dst)
                    prune_image_cache(st["dir"])
                    send_frame(s, {"id": rid, "ok": True, "path": dst, "bytes": st["written"]})
                elif op == "resolve_path":
                    p = expand(req.get("path"))
                    send_frame(s, {"id": rid, "ok": True, "path": os.path.realpath(p)})
                elif op == "stat_file":
                    p = expand(req.get("path"))
                    if not os.path.exists(p):
                        send_frame(s, {"id": rid, "ok": True, "exists": False, "is_dir": False, "size": 0, "mtime": 0.0})
                    else:
                        st = os.stat(p)
                        send_frame(s, {
                            "id": rid, "ok": True, "exists": True,
                            "is_dir": stat.S_ISDIR(st.st_mode),
                            "size": int(st.st_size),
                            "mtime": float(st.st_mtime),
                        })
                elif op == "read_file":
                    p = expand(req.get("path"))
                    max_b = min(int(req.get("max_bytes") or 20971520), MAX_PAYLOAD)
                    with open(p, "rb") as fh:
                        data = fh.read(max_b + 1)
                    if len(data) > max_b:
                        send_frame(s, {"id": rid, "ok": False, "error": "file_too_large"})
                    else:
                        send_frame(s, {"id": rid, "ok": True, "bytes": len(data)}, data)
                elif op == "list_dir":
                    p = expand(req.get("path"))
                    limit = max(1, min(int(req.get("limit") or 500), 2000))
                    show_hidden = bool(req.get("show_hidden", True))
                    items = []
                    truncated = False
                    with os.scandir(p) as it:
                        for e in it:
                            if not show_hidden and e.name.startswith("."):
                                continue
                            if len(items) >= limit:
                                truncated = True
                                break
                            try:
                                is_link = e.is_symlink()
                                st = os.stat(e.path) if is_link else e.stat(follow_symlinks=False)
                                items.append({
                                    "name": e.name,
                                    "full_path": e.path,
                                    "is_dir": stat.S_ISDIR(st.st_mode),
                                    "is_symlink": is_link,
                                    "size": int(st.st_size),
                                    "mtime": float(st.st_mtime),
                                })
                            except OSError:
                                continue
                    send_frame(s, {"id": rid, "ok": True, "entries": items, "truncated": truncated})
                elif op == "search_files":
                    root = os.path.realpath(expand(req.get("root")))
                    q = str(req.get("query") or "").lower()
                    limit = max(1, min(int(req.get("limit") or 200), 500))
                    skip_dirs = {".git", "node_modules", ".build", "DerivedData", "target", ".next", "dist", "build", "__pycache__", ".venv", "venv"}
                    matches = []
                    for cur, dirs, files in os.walk(root):
                        dirs[:] = [d for d in dirs if d not in skip_dirs]
                        for fn in files:
                            full = os.path.join(cur, fn)
                            rel = os.path.relpath(full, root)
                            if not q or q in rel.lower():
                                matches.append(rel)
                                if len(matches) >= limit:
                                    break
                        if len(matches) >= limit:
                            break
                    send_frame(s, {"id": rid, "ok": True, "paths": matches})
                elif op == "write_file_atomic":
                    target = expand(req.get("path"))
                    expected = req.get("expected_mtime")
                    mode = 0o644
                    if os.path.exists(target):
                        st = os.stat(target)
                        mode = st.st_mode & 0o777
                        if expected is not None and abs(st.st_mtime - float(expected)) > 1.0:
                            send_frame(s, {"id": rid, "ok": True, "conflict": True, "remote_mtime": float(st.st_mtime)})
                            continue
                    parent = os.path.dirname(target) or "."
                    os.makedirs(parent, exist_ok=True)
                    fd, tmp = tempfile.mkstemp(prefix=".adeck-save-", dir=parent)
                    try:
                        with os.fdopen(fd, "wb") as fh:
                            fh.write(payload)
                        os.chmod(tmp, mode)
                        os.replace(tmp, target)
                        new_st = os.stat(target)
                        send_frame(s, {"id": rid, "ok": True, "conflict": False, "new_mtime": float(new_st.st_mtime)})
                    except Exception:
                        try:
                            os.unlink(tmp)
                        except OSError:
                            pass
                        raise
                elif op == "fs_mutate":
                    action = str(req.get("action") or "")
                    p = expand(req.get("path"))
                    if action == "create_file":
                        parent = os.path.dirname(p)
                        if parent:
                            os.makedirs(parent, exist_ok=True)
                        with open(p, "ab"):
                            pass
                    elif action == "mkdir":
                        os.makedirs(p, exist_ok=True)
                    elif action == "rename":
                        dst = expand(req.get("dest"))
                        os.rename(p, dst)
                    elif action == "remove":
                        if os.path.islink(p) or os.path.isfile(p):
                            os.unlink(p)
                        elif os.path.isdir(p):
                            shutil.rmtree(p)
                    else:
                        send_frame(s, {"id": rid, "ok": False, "error": "unsupported_action"})
                        continue
                    send_frame(s, {"id": rid, "ok": True})
                elif op == "detect_agent_clis":
                    home = os.path.expanduser("~")
                    extra = [
                        f"{home}/.local/bin", f"{home}/bin", "/opt/homebrew/bin",
                        "/usr/local/bin", f"{home}/.opencode/bin", f"{home}/.npm-global/bin",
                        f"{home}/.bun/bin", f"{home}/.cargo/bin",
                    ]
                    nvm_root = os.path.join(home, ".nvm", "versions", "node")
                    if os.path.isdir(nvm_root):
                        try:
                            for v in os.listdir(nvm_root):
                                extra.append(os.path.join(nvm_root, v, "bin"))
                        except OSError:
                            pass
                    search_path = os.environ.get("PATH", "") + ":" + ":".join(extra)
                    requested = req.get("clis") or list(ALLOWED_AGENT_CLIS)
                    found = [c for c in requested if c in ALLOWED_AGENT_CLIS and shutil.which(c, path=search_path)]
                    send_frame(s, {"id": rid, "ok": True, "clis": found})
                elif op == "detect_git_op":
                    d = expand(req.get("git_dir"))
                    res = {"id": rid, "ok": True, "kind": None}
                    if os.path.isdir(os.path.join(d, "rebase-merge")):
                        res["kind"] = "rebase-merge"
                        for k, fn in (("current", "msgnum"), ("total", "end")):
                            try:
                                res[k] = int(open(os.path.join(d, "rebase-merge", fn)).read().strip())
                            except Exception:
                                pass
                    elif os.path.isdir(os.path.join(d, "rebase-apply")):
                        res["kind"] = "rebase-apply"
                        for k, fn in (("current", "next"), ("total", "last")):
                            try:
                                res[k] = int(open(os.path.join(d, "rebase-apply", fn)).read().strip())
                            except Exception:
                                pass
                    elif os.path.exists(os.path.join(d, "MERGE_HEAD")):
                        res["kind"] = "merge"
                    elif os.path.exists(os.path.join(d, "CHERRY_PICK_HEAD")):
                        res["kind"] = "cherry-pick"
                    elif os.path.exists(os.path.join(d, "REVERT_HEAD")):
                        res["kind"] = "revert"
                    send_frame(s, res)
                elif op == "git":
                    cwd = expand(req.get("cwd"))
                    args = [str(a) for a in (req.get("args") or [])]
                    sub = next((a for a in args if not a.startswith("-")), "")
                    if sub not in ALLOWED_GIT_SUBCMDS:
                        send_frame(s, {"id": rid, "ok": False, "error": f"git_subcommand_not_allowed:{sub}"})
                        continue
                    timeout = max(1.0, min(float(req.get("timeout") or 15.0), 60.0))
                    run_kw = {"input": payload} if payload else {"stdin": subprocess.DEVNULL}
                    proc = subprocess.run(
                        ["git", "-C", cwd] + args,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                        timeout=timeout,
                        shell=False,
                        **run_kw,
                    )
                    out_b = proc.stdout[:MAX_PAYLOAD]
                    err_s = proc.stderr[:65536].decode("utf-8", errors="replace")
                    send_frame(s, {
                        "id": rid, "ok": True,
                        "exit_code": int(proc.returncode),
                        "stderr": err_s,
                    }, out_b)
                else:
                    send_frame(s, {"id": rid, "ok": False, "error": f"unknown_op:{op}"})
            except Exception as exc:
                send_frame(s, {"id": rid, "ok": False, "error": str(exc)})
    finally:
        cleanup_uploads()
        try:
            s.close()
        except OSError:
            pass

if __name__ == "__main__":
    main()
"#;
