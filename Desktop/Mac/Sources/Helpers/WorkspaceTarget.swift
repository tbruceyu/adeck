import AdeckCore
import Foundation

/// Identifies a remote SSH directory reachable over an active tab's secure
/// reverse-SSH RPC channel (`RemoteSSHChannelBroker`) or legacy ControlMaster socket.
struct RemoteWorkspaceEndpoint: Codable, Equatable, Hashable, Sendable {
    let surfaceId: String
    let hostKey: String
    let displayHost: String
    let sshTarget: String
    let port: Int?
    let controlSocketPath: String?
    let remotePath: String

    var hasLiveRPCChannel: Bool {
        RemoteSSHChannelBroker.shared.hasLiveChannel(forSurfaceId: surfaceId)
    }

    /// Resolves the ControlMaster socket path, lazily re-reading `.meta` when
    /// the endpoint was constructed before `adeck +ssh` finished `ssh -G`.
    var resolvedControlSocketPath: String? {
        if let controlSocketPath, !controlSocketPath.isEmpty {
            return controlSocketPath
        }
        return SSHControlSessionStore.load(forSurfaceId: surfaceId)?.controlPath
    }

    var hasLiveControlSocket: Bool {
        SSHControlSessionStore.hasLiveControlSocket(resolvedControlSocketPath) || hasLiveRPCChannel
    }

    func withPath(_ newPath: String) -> RemoteWorkspaceEndpoint {
        RemoteWorkspaceEndpoint(
            surfaceId: surfaceId,
            hostKey: hostKey,
            displayHost: displayHost,
            sshTarget: sshTarget,
            port: port,
            controlSocketPath: controlSocketPath,
            remotePath: newPath
        )
    }

    var displayName: String {
        let trimmed = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "~" { return "~" }
        if trimmed == "/" { return "/" }
        let last = (trimmed as NSString).lastPathComponent
        return last.isEmpty ? trimmed : last
    }

    /// Human-readable host badge for UI surfaces.
    /// Short aliases without a username (e.g. `devbox`) get a leading `@`
    /// (`@devbox`), while explicit `user@host` targets already contain `@`
    /// and are shown verbatim without a duplicate leading `@`.
    var formattedHostLabel: String {
        Self.formatHostLabel(displayHost)
    }

    static func formatHostLabel(_ host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return trimmed.contains("@") ? trimmed : "@\(trimmed)"
    }
}

/// Unified target for right-sidebar panels (File Tree, Git Changes, Diff Review, Agent History).
enum WorkspaceTarget: Equatable, Hashable, Sendable {
    case local(URL)
    case remote(RemoteWorkspaceEndpoint)

    var localURL: URL? {
        if case .local(let url) = self { return url }
        return nil
    }

    var remoteEndpoint: RemoteWorkspaceEndpoint? {
        if case .remote(let ep) = self { return ep }
        return nil
    }

    var isRemote: Bool {
        if case .remote = self { return true }
        return false
    }

    var displayPath: String {
        switch self {
        case .local(let url):
            return url.path(percentEncoded: false)
        case .remote(let endpoint):
            return endpoint.remotePath
        }
    }
}

/// Resolves whether a `Ghostty.SurfaceView` currently points to a local directory or
/// a remote SSH host + remote directory.
enum WorkspaceTargetResolver {
    @MainActor
    static func localDirectoryPath(
        for surface: Ghostty.SurfaceView?,
        reportedOverride: String? = nil,
        useReportedOverride: Bool = false,
        preferredLogical: String? = nil
    ) -> String? {
        guard let surface else { return nil }
        let model = surface.surfaceModel
        return SidebarDirectoryResolver.directory(
            reported: useReportedOverride ? reportedOverride : surface.pwd,
            foreground: model?.foregroundCwd,
            executable: model?.foregroundExecutablePath,
            terminalShell: model?.terminalShellCwd,
            preferredLogical: preferredLogical
        )
    }

    @MainActor
    static func localDirectoryURL(
        for surface: Ghostty.SurfaceView?,
        reportedOverride: String? = nil,
        useReportedOverride: Bool = false,
        preferredLogical: String? = nil
    ) -> URL? {
        guard let path = localDirectoryPath(
            for: surface,
            reportedOverride: reportedOverride,
            useReportedOverride: useReportedOverride,
            preferredLogical: preferredLogical
        ), !path.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    /// Single canonical local directory resolver shared by both the Left Rail
    /// (`TabGroupTabsStore`) and Right Sidebar (`TerminalWorkspaceHostView` /
    /// `TabGroupChromeCoordinator`).
    ///
    /// Order:
    /// 1. Stable PTY root shell / logical directory (`localDirectoryPath`).
    /// 2. Live surface effective working directory (`surface.effectivePwd`).
    /// 3. Restored / hibernated tab's persisted `deferredWorkingDirectory`.
    @MainActor
    static func canonicalLocalDirectoryPath(
        for surface: Ghostty.SurfaceView?,
        deferredWorkingDirectory: String? = nil,
        preferredLogical: String? = nil
    ) -> String? {
        if let resolved = localDirectoryPath(
            for: surface,
            preferredLogical: preferredLogical
        ), !resolved.isEmpty {
            return resolved
        }
        if let effective = surface?.effectivePwd, !effective.isEmpty {
            return effective
        }
        if let deferred = deferredWorkingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
           !deferred.isEmpty {
            return deferred
        }
        return nil
    }

    @MainActor
    static func canonicalLocalDirectoryURL(
        for surface: Ghostty.SurfaceView?,
        deferredWorkingDirectory: String? = nil,
        preferredLogical: String? = nil
    ) -> URL? {
        guard let path = canonicalLocalDirectoryPath(
            for: surface,
            deferredWorkingDirectory: deferredWorkingDirectory,
            preferredLogical: preferredLogical
        ) else {
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    /// Single canonical `WorkspaceTarget` resolver shared by Right Sidebar
    /// panels (Agent, Changes, File Tree) and aligned with the Left Rail's
    /// `canonicalLocalDirectoryPath`.
    @MainActor
    static func canonicalTarget(
        for surface: Ghostty.SurfaceView?,
        deferredWorkingDirectory: String? = nil,
        preferredLogical: String? = nil
    ) -> WorkspaceTarget? {
        if let surface, case .remote = surface.sshConnectionState {
            return resolve(for: surface, preferredLogical: preferredLogical)
        }
        guard let url = canonicalLocalDirectoryURL(
            for: surface,
            deferredWorkingDirectory: deferredWorkingDirectory,
            preferredLogical: preferredLogical
        ) else {
            return nil
        }
        return .local(url)
    }

    @MainActor
    static func resolve(
        for surface: Ghostty.SurfaceView?,
        preferredLogical: String? = nil
    ) -> WorkspaceTarget? {
        guard let surface else { return nil }
        if case .remote(let identity) = surface.sshConnectionState {
            let meta = SSHControlSessionStore.load(forSurfaceId: surface.id.uuidString)
            let rawRemoteDir = surface.currentRemoteWorkingDirectory()
                ?? surface.remotePwd
                ?? "~"
            let normalizedDir = normalizeRemotePath(rawRemoteDir)
            let endpoint = RemoteWorkspaceEndpoint(
                surfaceId: surface.id.uuidString,
                hostKey: meta?.hostKey ?? identity.groupLabel,
                displayHost: meta?.displayHost ?? surface.remoteHostName ?? identity.groupLabel,
                sshTarget: meta?.sshTarget ?? identity.groupLabel,
                port: meta?.port ?? identity.port,
                controlSocketPath: meta?.controlPath,
                remotePath: normalizedDir
            )
            return .remote(endpoint)
        }

        guard let url = localDirectoryURL(
            for: surface,
            preferredLogical: preferredLogical
        ) else { return nil }
        return .local(url)
    }

    static func normalizeRemotePath(_ raw: String) -> String {
        DeskCoreFFIJSON.takeString(raw.withCString { adeck_desk_remote_normalize_path($0) }) ?? "~"
    }
}

/// One entry returned from a remote SSH directory listing.
struct RemoteWorkspaceEntry: Equatable, Hashable, Sendable {
    let name: String
    let fullPath: String
    let isDirectory: Bool
    let isSymlink: Bool
    let size: Int64
    let mtime: Double
}

struct RemoteFileStat: Equatable, Sendable {
    let exists: Bool
    let isDirectory: Bool
    let size: Int64
    let mtime: Double
}

/// Remote filesystem operations running over `RemoteSSHExecutor` (ControlMaster socket).
enum RemoteWorkspaceFS {
    static let maxDirectoryEntries = 10_000

    /// Resolve a remote path (expanding leading `~`) into an absolute canonical path.
    static func resolveAbsolutePath(
        _ path: String,
        endpoint: RemoteWorkspaceEndpoint
    ) -> String? {
        if let channel = RemoteSSHChannelBroker.shared.channel(forSurfaceId: endpoint.surfaceId),
           let resolved = channel.resolveAbsolutePathSync(path) {
            return resolved
        }
        guard let sock = endpoint.resolvedControlSocketPath,
              SSHControlSessionStore.hasLiveControlSocket(sock) else { return nil }
        let script = """
        python3 -c 'import os, sys; p = os.path.expanduser(sys.argv[1]); print(os.path.realpath(p))' \(RemoteSSHExecutor.shellQuote(path)) 2>/dev/null || { cd -- \(remoteCdExpr(path)) 2>/dev/null && pwd; }
        """
        let res = RemoteSSHExecutor.runSync(
            controlSocketPath: sock,
            target: endpoint.sshTarget,
            port: endpoint.port,
            remoteCommand: script,
            timeout: 8
        )
        guard res.ok else { return nil }
        let resolved = res.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        return resolved.isEmpty ? nil : resolved
    }

    /// Read up to `maxDirectoryEntries` entries of a remote directory in a single SSH exec.
    static func readDirectoryBounded(
        path: String,
        endpoint: RemoteWorkspaceEndpoint,
        limit: Int = maxDirectoryEntries
    ) -> (entries: [RemoteWorkspaceEntry], isTruncated: Bool)? {
        if let channel = RemoteSSHChannelBroker.shared.channel(forSurfaceId: endpoint.surfaceId),
           let res = channel.listDirectorySync(path, limit: limit) {
            let mapped = res.entries.map {
                RemoteWorkspaceEntry(
                    name: $0.name,
                    fullPath: $0.fullPath,
                    isDirectory: $0.isDirectory,
                    isSymlink: $0.isSymlink,
                    size: $0.size,
                    mtime: $0.mtime
                )
            }
            return (mapped, res.isTruncated)
        }
        guard let sock = endpoint.resolvedControlSocketPath,
              SSHControlSessionStore.hasLiveControlSocket(sock) else { return nil }
        let py = """
        import os, sys
        root = os.path.realpath(os.path.expanduser(sys.argv[1]))
        limit = int(sys.argv[2])
        entries = []
        truncated = False
        try:
            with os.scandir(root) as it:
                for entry in it:
                    if len(entries) >= limit:
                        truncated = True
                        break
                    try:
                        is_link = entry.is_symlink()
                        is_dir = entry.is_dir(follow_symlinks=True)
                        st = entry.stat(follow_symlinks=True)
                        size = st.st_size
                        mtime = st.st_mtime
                    except OSError:
                        is_link = entry.is_symlink()
                        is_dir = False
                        size = 0
                        mtime = 0
                    kind = "d" if is_dir else "f"
                    link = "1" if is_link else "0"
                    entries.append(f"{kind}\\t{link}\\t{size}\\t{mtime:.3f}\\t{entry.name}\\t{entry.path}")
        except OSError:
            sys.exit(2)
        sys.stdout.write(("1\\0" if truncated else "0\\0") + "\\0".join(entries))
        """
        let cmd = "python3 -c \(RemoteSSHExecutor.shellQuote(py)) \(RemoteSSHExecutor.shellQuote(path)) \(limit)"
        let res = RemoteSSHExecutor.runSync(
            controlSocketPath: sock,
            target: endpoint.sshTarget,
            port: endpoint.port,
            remoteCommand: cmd,
            timeout: 12
        )
        guard res.ok else { return nil }
        return parseDirectoryListing(res.stdout)
    }

    static func parseDirectoryListing(_ data: Data) -> (entries: [RemoteWorkspaceEntry], isTruncated: Bool) {
        struct RawEntry: Decodable {
            let name: String
            let full_path: String
            let is_dir: Bool
            let is_symlink: Bool
            let size: Int64
            let mtime: Double
        }
        struct RawListing: Decodable {
            let entries: [RawEntry]
            let truncated: Bool
        }
        let rawJSON = data.withUnsafeBytes { buf -> String? in
            let ptr = buf.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return DeskCoreFFIJSON.takeString(adeck_desk_remote_parse_dir_listing_json(ptr, buf.count))
        }
        guard let rawJSON,
              let decoded = DeskCoreFFIJSON.decode(RawListing.self, from: rawJSON) else {
            return ([], false)
        }
        let mapped = decoded.entries.map {
            RemoteWorkspaceEntry(
                name: $0.name,
                fullPath: $0.full_path,
                isDirectory: $0.is_dir,
                isSymlink: $0.is_symlink,
                size: $0.size,
                mtime: $0.mtime
            )
        }
        return (mapped, decoded.truncated)
    }

    /// Recursive file search on the remote host (prefers secure RPC channel, falls back to `rg`/`fd`/`find`).
    static func searchFiles(
        rootPath: String,
        query: String,
        endpoint: RemoteWorkspaceEndpoint,
        limit: Int = 200
    ) -> [RemoteWorkspaceEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if let channel = RemoteSSHChannelBroker.shared.channel(forSurfaceId: endpoint.surfaceId) {
            let resolvedRoot = channel.resolveAbsolutePathSync(rootPath) ?? rootPath
            if let relPaths = channel.searchFilesSync(root: resolvedRoot, query: trimmed, limit: limit) {
                let prefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
                return relPaths.map { rel in
                    let full = rel.hasPrefix("/") ? rel : prefix + rel
                    let name = (rel as NSString).lastPathComponent
                    return RemoteWorkspaceEntry(
                        name: name,
                        fullPath: full,
                        isDirectory: false,
                        isSymlink: false,
                        size: 0,
                        mtime: 0
                    )
                }
            }
        }
        guard let sock = endpoint.resolvedControlSocketPath,
              SSHControlSessionStore.hasLiveControlSocket(sock) else { return [] }

        let py = """
        import os, subprocess, sys
        root = os.path.realpath(os.path.expanduser(sys.argv[1]))
        needle = sys.argv[2].lower()
        limit = int(sys.argv[3])
        paths = []
        for cmd in (["rg", "--files", "--hidden", "--glob", "!.git"], ["fd", "-t", "f", "--hidden", "--exclude", ".git"]):
            try:
                out = subprocess.check_output(cmd, cwd=root, stderr=subprocess.DEVNULL, timeout=8)
                paths = [line for line in out.decode("utf-8", "replace").splitlines() if line]
                break
            except Exception:
                continue
        if not paths:
            for cur, dirs, files in os.walk(root):
                dirs[:] = [d for d in dirs if d not in (".git", "node_modules", ".build", "target")]
                rel_base = os.path.relpath(cur, root)
                for fn in files:
                    rel = fn if rel_base == "." else os.path.join(rel_base, fn)
                    paths.append(rel)
                    if len(paths) >= 20000:
                        break
                if len(paths) >= 20000:
                    break
        matches = []
        for rel in paths:
            if needle in rel.lower():
                full = os.path.join(root, rel)
                matches.append(f"f\\t0\\t0\\t0\\t{os.path.basename(rel)}\\t{full}")
                if len(matches) >= limit:
                    break
        sys.stdout.write("0\\0" + "\\0".join(matches))
        """
        let cmd = "python3 -c \(RemoteSSHExecutor.shellQuote(py)) \(RemoteSSHExecutor.shellQuote(rootPath)) \(RemoteSSHExecutor.shellQuote(trimmed)) \(limit)"
        let res = RemoteSSHExecutor.runSync(
            controlSocketPath: sock,
            target: endpoint.sshTarget,
            port: endpoint.port,
            remoteCommand: cmd,
            timeout: 12
        )
        guard res.ok else { return [] }
        return parseDirectoryListing(res.stdout).entries
    }

    static func statFile(path: String, endpoint: RemoteWorkspaceEndpoint) -> RemoteFileStat? {
        if let channel = RemoteSSHChannelBroker.shared.channel(forSurfaceId: endpoint.surfaceId),
           let st = channel.statFileSync(path) {
            return RemoteFileStat(
                exists: st.exists,
                isDirectory: st.isDirectory,
                size: st.size,
                mtime: st.mtime
            )
        }
        guard let sock = endpoint.resolvedControlSocketPath,
              SSHControlSessionStore.hasLiveControlSocket(sock) else { return nil }
        let py = """
        import os, sys
        p = os.path.expanduser(sys.argv[1])
        if not os.path.exists(p):
            print("0\\t0\\t0\\t0")
        else:
            st = os.stat(p)
            print(f"1\\t{1 if os.path.isdir(p) else 0}\\t{st.st_size}\\t{st.st_mtime:.6f}")
        """
        let cmd = "python3 -c \(RemoteSSHExecutor.shellQuote(py)) \(RemoteSSHExecutor.shellQuote(path))"
        let res = RemoteSSHExecutor.runSync(
            controlSocketPath: sock,
            target: endpoint.sshTarget,
            port: endpoint.port,
            remoteCommand: cmd,
            timeout: 8
        )
        guard res.ok else { return nil }
        let parts = res.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\t")
        guard parts.count == 4 else { return nil }
        return RemoteFileStat(
            exists: parts[0] == "1",
            isDirectory: parts[1] == "1",
            size: Int64(parts[2]) ?? 0,
            mtime: Double(parts[3]) ?? 0
        )
    }

    static func readFile(
        path: String,
        endpoint: RemoteWorkspaceEndpoint,
        maxBytes: Int = 25 * 1024 * 1024
    ) -> Data? {
        if let channel = RemoteSSHChannelBroker.shared.channel(forSurfaceId: endpoint.surfaceId),
           let data = channel.readFileSync(path, maxBytes: maxBytes) {
            return data
        }
        guard let sock = endpoint.resolvedControlSocketPath,
              SSHControlSessionStore.hasLiveControlSocket(sock) else { return nil }
        let cmd = "cat -- \(remoteCdExpr(path))"
        let res = RemoteSSHExecutor.runSync(
            controlSocketPath: sock,
            target: endpoint.sshTarget,
            port: endpoint.port,
            remoteCommand: cmd,
            maxStdoutBytes: maxBytes,
            timeout: 30
        )
        return res.ok ? res.stdout : nil
    }

    struct RemoteAgentSessionEntry: Equatable, Sendable {
        let sourceID: String
        let sessionID: String
        let title: String
        let titleIsSummary: Bool
        let transcriptPath: String
        let lastModified: Date
    }

    /// Lists recorded Claude Code and Codex session transcripts for `cwd` on
    /// the remote SSH host in a single ControlMaster round-trip.
    static func listAgentSessions(
        cwd: String,
        endpoint: RemoteWorkspaceEndpoint,
        limit: Int = 50
    ) -> [RemoteAgentSessionEntry] {
        guard let sock = endpoint.resolvedControlSocketPath,
              !cwd.isEmpty else { return [] }
        let py = """
        import glob, json, os, re, sys
        raw_cwd = sys.argv[1]
        limit = int(sys.argv[2])
        cwd = os.path.realpath(os.path.expanduser(raw_cwd))
        home = os.path.expanduser("~")
        results = []

        def clean_title(text):
            if not text:
                return ""
            text = re.sub(r"\\s+", " ", str(text)).strip()
            return text[:160]

        def claude_meta(path):
            title = ""
            is_summary = False
            try:
                with open(path, "r", encoding="utf-8", errors="replace") as fh:
                    first_lines = []
                    for _ in range(40):
                        line = fh.readline()
                        if not line:
                            break
                        first_lines.append(line)
                for line in first_lines:
                    if not line.strip().startswith("{"):
                        continue
                    try:
                        obj = json.loads(line)
                    except Exception:
                        continue
                    t = obj.get("type")
                    if t == "summary" and obj.get("summary"):
                        return clean_title(obj["summary"]), True
                    if t == "ai-title" and obj.get("aiTitle"):
                        return clean_title(obj["aiTitle"]), True
                    if t == "user" and not title:
                        msg = obj.get("message")
                        if isinstance(msg, dict):
                            content = msg.get("content")
                            if isinstance(content, str) and not content.startswith("<"):
                                title = clean_title(content)
                            elif isinstance(content, list):
                                for part in content:
                                    if isinstance(part, dict) and part.get("type") == "text":
                                        txt = part.get("text", "")
                                        if txt and not txt.startswith("<"):
                                            title = clean_title(txt)
                                            break
                try:
                    size = os.path.getsize(path)
                    if size > 0:
                        with open(path, "rb") as fh:
                            fh.seek(max(0, size - 16384))
                            tail = fh.read().decode("utf-8", errors="replace")
                        for line in reversed(tail.splitlines()):
                            if "ai-title" in line or '"summary"' in line:
                                try:
                                    obj = json.loads(line)
                                except Exception:
                                    continue
                                if obj.get("type") == "ai-title" and obj.get("aiTitle"):
                                    return clean_title(obj["aiTitle"]), True
                                if obj.get("type") == "summary" and obj.get("summary"):
                                    return clean_title(obj["summary"]), True
                except OSError:
                    pass
            except OSError:
                pass
            return title, is_summary

        # 1. Claude Code sessions (~/.claude/projects/<encoded-cwd>/*.jsonl)
        encoded = re.sub(r"[^A-Za-z0-9-]", "-", cwd)
        claude_dir = os.path.join(home, ".claude", "projects", encoded)
        if os.path.isdir(claude_dir):
            cand = []
            try:
                with os.scandir(claude_dir) as it:
                    for e in it:
                        if not e.name.endswith(".jsonl") or e.name.startswith("agent-"):
                            continue
                        try:
                            st = e.stat()
                            if st.st_size > 0:
                                cand.append((st.st_mtime, e.name[:-6], e.path))
                        except OSError:
                            continue
            except OSError:
                pass
            cand.sort(key=lambda x: x[0], reverse=True)
            for mtime, sid, path in cand[:limit]:
                title, is_summary = claude_meta(path)
                results.append((mtime, "claude", sid, "1" if is_summary else "0", title or sid[:8], path))

        # 2. Codex sessions (~/.codex/sessions/YYYY/MM/DD/*.jsonl)
        codex_root = os.path.join(home, ".codex", "sessions")
        if os.path.isdir(codex_root):
            codex_files = []
            for p in glob.glob(os.path.join(codex_root, "*", "*", "*", "*.jsonl")):
                try:
                    st = os.stat(p)
                    if st.st_size > 0:
                        codex_files.append((st.st_mtime, p))
                except OSError:
                    continue
            codex_files.sort(key=lambda x: x[0], reverse=True)
            matched = 0
            for mtime, path in codex_files[:400]:
                if matched >= limit:
                    break
                try:
                    with open(path, "r", encoding="utf-8", errors="replace") as fh:
                        first = fh.readline()
                        if not first or '"subagent"' in first:
                            continue
                        meta = json.loads(first)
                        payload = meta.get("payload") or {}
                        rec_cwd = payload.get("cwd") or ""
                        if not rec_cwd or os.path.realpath(os.path.expanduser(rec_cwd)) != cwd:
                            continue
                        sid = payload.get("id") or os.path.basename(path)[:-6]
                        title = ""
                        for _ in range(30):
                            line = fh.readline()
                            if not line:
                                break
                            if '"user_message"' in line or '"role":"user"' in line or '"role": "user"' in line:
                                try:
                                    obj = json.loads(line)
                                except Exception:
                                    continue
                                p2 = obj.get("payload") or {}
                                if p2.get("type") == "user_message" and p2.get("message"):
                                    title = clean_title(p2["message"])
                                    break
                        results.append((mtime, "codex", sid, "0", title or sid[:8], path))
                        matched += 1
                except Exception:
                    continue

        # 3. Antigravity (`agy`) sessions (~/.gemini/antigravity-cli/conversation_summaries.db)
        agy_root = os.path.join(home, ".gemini", "antigravity-cli")
        agy_db = os.path.join(agy_root, "conversation_summaries.db")
        if os.path.isfile(agy_db):
            try:
                import sqlite3
                from urllib.parse import urlparse, unquote
                try:
                    # Use query_only on a normal connection so WAL-mode DBs without
                    # an active -shm file (after clean writer exit) remain readable.
                    conn = sqlite3.connect(agy_db, timeout=1.0)
                    conn.execute("PRAGMA query_only = ON")
                except Exception:
                    conn = sqlite3.connect(f"file:{agy_db}?mode=ro", uri=True)
                try:
                    cur = conn.execute(
                        "SELECT conversation_id, title, preview, workspace_uris, parent_conversation_id, nesting_depth "
                        "FROM conversation_summaries ORDER BY last_modified_time DESC LIMIT 200"
                    )
                    matched_agy = 0
                    for sid, title, preview, raw_uris, parent_id, depth in cur.fetchall():
                        if matched_agy >= limit:
                            break
                        if not sid or parent_id or (depth or 0) > 0:
                            continue
                        try:
                            uris = json.loads(raw_uris or "[]")
                        except Exception:
                            uris = []
                        ws_match = False
                        for uri in uris:
                            if not isinstance(uri, str):
                                continue
                            ws_path = unquote(urlparse(uri).path) if uri.startswith("file://") else uri
                            if ws_path and os.path.realpath(os.path.expanduser(ws_path)) == cwd:
                                ws_match = True
                                break
                        if not ws_match:
                            continue
                        logs_dir = os.path.join(agy_root, "brain", sid, ".system_generated", "logs")
                        full_tpath = os.path.join(logs_dir, "transcript_full.jsonl")
                        tpath = full_tpath if os.path.isfile(full_tpath) else os.path.join(logs_dir, "transcript.jsonl")
                        if not os.path.isfile(tpath):
                            continue
                        try:
                            mtime = os.path.getmtime(tpath)
                        except OSError:
                            continue
                        cleaned = clean_title(title)
                        is_sum = bool(cleaned and cleaned.lower() != "(untitled)")
                        label = cleaned if is_sum else (clean_title(preview) or sid[:8])
                        results.append((mtime, "agy", sid, "1" if is_sum else "0", label, tpath))
                        matched_agy += 1
                finally:
                    conn.close()
            except Exception:
                pass

        results.sort(key=lambda x: x[0], reverse=True)
        out = []
        for mtime, src, sid, is_sum, title, path in results[:limit]:
            safe_title = title.replace("\\t", " ").replace("\\0", " ")
            out.append(f"{src}\\t{sid}\\t{mtime:.3f}\\t{is_sum}\\t{safe_title}\\t{path}")
        sys.stdout.write("\\0".join(out))
        """
        let cmd = "python3 -c \(RemoteSSHExecutor.shellQuote(py)) \(RemoteSSHExecutor.shellQuote(cwd)) \(limit)"
        let res = RemoteSSHExecutor.runSync(
            controlSocketPath: sock,
            target: endpoint.sshTarget,
            port: endpoint.port,
            remoteCommand: cmd,
            timeout: 10
        )
        guard res.ok else { return [] }
        return parseAgentSessionList(res.stdout)
    }

    static func parseAgentSessionList(_ data: Data) -> [RemoteAgentSessionEntry] {
        struct RawSession: Decodable {
            let source_id: String
            let session_id: String
            let title: String
            let title_is_summary: Bool
            let transcript_path: String
            let last_modified_secs: Double
        }
        guard !data.isEmpty else { return [] }
        let rawJSON = data.withUnsafeBytes { buf -> String? in
            let ptr = buf.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return DeskCoreFFIJSON.takeString(adeck_desk_remote_parse_agent_sessions_json(ptr, buf.count))
        }
        guard let rawJSON,
              let decoded = DeskCoreFFIJSON.decode([RawSession].self, from: rawJSON) else {
            return []
        }
        return decoded.map {
            RemoteAgentSessionEntry(
                sourceID: $0.source_id,
                sessionID: $0.session_id,
                title: $0.title,
                titleIsSummary: $0.title_is_summary,
                transcriptPath: $0.transcript_path,
                lastModified: Date(timeIntervalSince1970: $0.last_modified_secs)
            )
        }
    }

    static let supportedRemoteAgentCLIs: [String] = [
        "claude",
        "codex",
        "cursor-agent",
        "agent",
        "gemini",
        "agy",
        "opencode",
        "copilot",
        "kimi",
        "kiro",
        "kiro-cli",
        "qodercli",
        "traecli",
        "traex",
        "hermes",
        "pi",
    ]

    /// Probe an authenticated remote SSH host over its live ControlMaster socket
    /// to check which supported AI agent CLI binaries are installed.
    /// Returns `nil` when the host is unreachable or not logged in via ControlMaster,
    /// or a (possibly empty) list of detected CLI binary names.
    static func detectInstalledAgentCLIs(endpoint: RemoteWorkspaceEndpoint) -> [String]? {
        if let channel = RemoteSSHChannelBroker.shared.channel(forSurfaceId: endpoint.surfaceId) {
            return channel.detectAgentCLIsSync(candidates: supportedRemoteAgentCLIs)
        }
        guard let sock = endpoint.resolvedControlSocketPath,
              SSHControlSessionStore.hasLiveControlSocket(sock) else {
            return nil
        }
        let binaryList = supportedRemoteAgentCLIs.joined(separator: " ")
        let probeScript = """
        PATH="$PATH:$HOME/.local/bin:$HOME/bin:/opt/homebrew/bin:/usr/local/bin:$HOME/.opencode/bin:$HOME/.npm-global/bin:$HOME/.bun/bin:$HOME/.cargo/bin"; \
        for d in "$HOME"/.nvm/versions/node/*/bin; do [ -d "$d" ] && PATH="$PATH:$d"; done; \
        export PATH; \
        for c in \(binaryList); do command -v "$c" >/dev/null 2>&1 && printf '%s\\n' "$c"; done; \
        exit 0
        """
        let res = RemoteSSHExecutor.runSync(
            controlSocketPath: sock,
            target: endpoint.sshTarget,
            port: endpoint.port,
            remoteCommand: probeScript,
            timeout: 6
        )
        guard res.ok else { return nil }
        return parseInstalledAgentCLIs(res.stdout)
    }

    static func parseInstalledAgentCLIs(_ data: Data) -> [String] {
        let rawJSON = data.withUnsafeBytes { buf -> String? in
            let ptr = buf.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return DeskCoreFFIJSON.takeString(adeck_desk_remote_parse_installed_clis_json(ptr, buf.count))
        }
        guard let rawJSON else { return [] }
        return DeskCoreFFIJSON.decode([String].self, from: rawJSON) ?? []
    }

    enum WriteResult: Equatable, Sendable {
        case saved(newMtime: Double)
        case conflict(remoteMtime: Double)
        case failed(String)
    }

    /// Atomically write `data` to `path` on the remote host (temp file + `os.replace`),
    /// preserving file mode and optionally guarding against remote mtime conflicts.
    static func writeFileAtomic(
        path: String,
        data: Data,
        endpoint: RemoteWorkspaceEndpoint,
        expectedMtime: Double?
    ) -> WriteResult {
        if let channel = RemoteSSHChannelBroker.shared.channel(forSurfaceId: endpoint.surfaceId) {
            switch channel.writeFileAtomicSync(path: path, data: data, expectedMtime: expectedMtime) {
            case .saved(let newMtime):
                return .saved(newMtime: newMtime)
            case .conflict(let remoteMtime):
                return .conflict(remoteMtime: remoteMtime)
            case .failed(let msg):
                return .failed(msg)
            }
        }
        guard let sock = endpoint.resolvedControlSocketPath else {
            return .failed("Remote SSH channel unavailable")
        }
        let py = """
        import os, sys, tempfile
        target = os.path.expanduser(sys.argv[1])
        expected = sys.argv[2]
        mode = 0o644
        if os.path.exists(target):
            st = os.stat(target)
            mode = st.st_mode & 0o777
            if expected:
                exp = float(expected)
                if abs(st.st_mtime - exp) > 1.0:
                    print(f"CONFLICT\\t{st.st_mtime:.6f}")
                    sys.exit(3)
        parent = os.path.dirname(target) or "."
        os.makedirs(parent, exist_ok=True)
        payload = sys.stdin.buffer.read()
        fd, tmp = tempfile.mkstemp(prefix=".adeck-save-", dir=parent)
        try:
            with os.fdopen(fd, "wb") as fh:
                fh.write(payload)
            os.chmod(tmp, mode)
            os.replace(tmp, target)
            new_st = os.stat(target)
            print(f"OK\\t{new_st.st_mtime:.6f}")
        except Exception as exc:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            sys.stderr.write(str(exc))
            sys.exit(1)
        """
        let expectedArg = expectedMtime.map { String(format: "%.6f", $0) } ?? ""
        let cmd = "python3 -c \(RemoteSSHExecutor.shellQuote(py)) \(RemoteSSHExecutor.shellQuote(path)) \(RemoteSSHExecutor.shellQuote(expectedArg))"
        let res = RemoteSSHExecutor.runSync(
            controlSocketPath: sock,
            target: endpoint.sshTarget,
            port: endpoint.port,
            remoteCommand: cmd,
            stdinData: data,
            timeout: 30
        )
        let out = res.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        if res.status == 3, out.hasPrefix("CONFLICT\t") {
            let mtime = Double(out.dropFirst("CONFLICT\t".count)) ?? 0
            return .conflict(remoteMtime: mtime)
        }
        if res.ok, out.hasPrefix("OK\t") {
            let mtime = Double(out.dropFirst("OK\t".count)) ?? 0
            return .saved(newMtime: mtime)
        }
        let err = res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
        return .failed(err.isEmpty ? "Remote save failed (exit \(res.status))" : err)
    }

    static func createFile(path: String, endpoint: RemoteWorkspaceEndpoint) -> Result<Void, Error> {
        if let channel = RemoteSSHChannelBroker.shared.channel(forSurfaceId: endpoint.surfaceId) {
            return channel.mutateFilesystemSync(action: "create_file", path: path)
        }
        return runSimpleMutation("touch -- \(RemoteSSHExecutor.shellQuote(path))", endpoint: endpoint)
    }

    static func createDirectory(path: String, endpoint: RemoteWorkspaceEndpoint) -> Result<Void, Error> {
        if let channel = RemoteSSHChannelBroker.shared.channel(forSurfaceId: endpoint.surfaceId) {
            return channel.mutateFilesystemSync(action: "mkdir", path: path)
        }
        return runSimpleMutation("mkdir -p -- \(RemoteSSHExecutor.shellQuote(path))", endpoint: endpoint)
    }

    static func renameItem(from oldPath: String, to newPath: String, endpoint: RemoteWorkspaceEndpoint) -> Result<Void, Error> {
        if let channel = RemoteSSHChannelBroker.shared.channel(forSurfaceId: endpoint.surfaceId) {
            return channel.mutateFilesystemSync(action: "rename", path: oldPath, dest: newPath)
        }
        return runSimpleMutation(
            "mv -- \(RemoteSSHExecutor.shellQuote(oldPath)) \(RemoteSSHExecutor.shellQuote(newPath))",
            endpoint: endpoint
        )
    }

    static func removeItem(path: String, endpoint: RemoteWorkspaceEndpoint) -> Result<Void, Error> {
        if let channel = RemoteSSHChannelBroker.shared.channel(forSurfaceId: endpoint.surfaceId) {
            return channel.mutateFilesystemSync(action: "remove", path: path)
        }
        return runSimpleMutation("rm -rf -- \(RemoteSSHExecutor.shellQuote(path))", endpoint: endpoint)
    }

    private static func runSimpleMutation(
        _ command: String,
        endpoint: RemoteWorkspaceEndpoint
    ) -> Result<Void, Error> {
        guard let sock = endpoint.resolvedControlSocketPath else {
            return .failure(NSError(domain: "RemoteWorkspaceFS", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "SSH ControlMaster socket unavailable",
            ]))
        }
        let res = RemoteSSHExecutor.runSync(
            controlSocketPath: sock,
            target: endpoint.sshTarget,
            port: endpoint.port,
            remoteCommand: command,
            timeout: 15
        )
        if res.ok {
            return .success(())
        }
        let msg = res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
        return .failure(NSError(domain: "RemoteWorkspaceFS", code: Int(res.status), userInfo: [
            NSLocalizedDescriptionKey: msg.isEmpty ? "Remote command failed (\(res.status))" : msg,
        ]))
    }

    struct RemoteImageUploadResult: Equatable, Sendable {
        let remotePath: String
        let byteCount: Int
    }

    enum RemoteImageUploadError: LocalizedError, Sendable {
        case channelUnavailable
        case invalidImage
        case tooLarge(maxBytes: Int)
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .channelUnavailable:
                return String(localized: "Remote upload unavailable (SSH ControlMaster connection is not ready)")
            case .invalidImage:
                return String(localized: "Unsupported or corrupted image data")
            case .tooLarge(let maxBytes):
                return String(
                    format: String(localized: "Image exceeds the %lld MB upload limit"),
                    maxBytes / (1024 * 1024)
                )
            case .failed(let message):
                return message
            }
        }
    }

    /// Returns true when the given SSH surface has either a live ControlMaster
    /// socket (default Otty-style transport) or an opt-in reverse-SSH RPC channel.
    static func hasLiveRemoteUploadTransport(
        surfaceId: String,
        endpoint: RemoteWorkspaceEndpoint? = nil
    ) -> Bool {
        let sock = endpoint?.resolvedControlSocketPath
            ?? SSHControlSessionStore.load(forSurfaceId: surfaceId)?.controlPath
        if SSHControlSessionStore.hasLiveControlSocket(sock) {
            return true
        }
        return RemoteSSHChannelBroker.shared.hasLiveChannel(forSurfaceId: surfaceId)
    }

    /// POSIX `sh` upload command run over ControlMaster stdin (`cat > "$tmp"`).
    /// Requires no remote `python3` or `-R` socket forwarding.
    static func buildControlMasterImageUploadCommand(filename: String) -> String {
        let quotedName = RemoteSSHExecutor.shellQuote(filename)
        return """
        sh -c 'umask 077; base="${XDG_CACHE_HOME:-$HOME/.cache}/adeck/pasted-images"; (mkdir -p "$base" && chmod 700 "$base") 2>/dev/null || { base="/tmp/adeck-images-$(id -u)"; mkdir -p "$base" && chmod 700 "$base"; }; tmp="$base/.tmp-$$-$1"; dst="$base/$1"; cat > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$dst" && printf "%s\\n" "$dst"; (find "$base" -maxdepth 1 -type f -name "pasted-*" -mmin +1440 -delete 2>/dev/null &)' _ \(quotedName)
        """
    }

    /// Uploads an image to the remote host over the active ControlMaster socket
    /// (zero-dependency POSIX `sh` + `cat`), falling back to an opt-in reverse-SSH
    /// RPC channel if active.
    static func uploadImage(
        data: Data,
        preferredExtension: String,
        surfaceId: String,
        endpoint: RemoteWorkspaceEndpoint? = nil,
        timeout: TimeInterval = 30
    ) async throws -> RemoteImageUploadResult {
        guard !data.isEmpty else { throw RemoteImageUploadError.invalidImage }
        guard data.count <= RemoteSSHChannelProtocol.maxSingleImageBytes else {
            throw RemoteImageUploadError.tooLarge(maxBytes: RemoteSSHChannelProtocol.maxSingleImageBytes)
        }
        guard let detectedExt = RemoteSSHChannelProtocol.detectImageExtension(from: data) else {
            throw RemoteImageUploadError.invalidImage
        }

        let meta = SSHControlSessionStore.load(forSurfaceId: surfaceId)
        let sock = endpoint?.resolvedControlSocketPath ?? meta?.controlPath
        if let sock, SSHControlSessionStore.hasLiveControlSocket(sock) {
            let target = endpoint?.sshTarget ?? meta?.sshTarget ?? ""
            let port = endpoint?.port ?? meta?.port
            guard !target.isEmpty else { throw RemoteImageUploadError.channelUnavailable }

            let ext = preferredExtension.isEmpty ? detectedExt : preferredExtension
            let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
            let filename = RemoteSSHChannelProtocol.makeSafeRemoteImageFilename(
                preferredExtension: ext,
                randomToken: String(token)
            )
            let remoteCommand = buildControlMasterImageUploadCommand(filename: filename)
            let result = await Task.detached(priority: .userInitiated) {
                RemoteSSHExecutor.runSync(
                    controlSocketPath: sock,
                    target: target,
                    port: port,
                    remoteCommand: remoteCommand,
                    stdinData: data,
                    maxStdoutBytes: 4096,
                    timeout: timeout
                )
            }.value
            guard result.ok else {
                let errText = result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                throw RemoteImageUploadError.failed(
                    errText.isEmpty ? "Remote image upload failed (\(result.status))" : errText
                )
            }
            let uploadedPath = result.stdoutString
                .split(whereSeparator: \.isNewline)
                .last
                .map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !uploadedPath.isEmpty else {
                throw RemoteImageUploadError.failed("Remote upload returned an empty path")
            }
            return RemoteImageUploadResult(remotePath: uploadedPath, byteCount: data.count)
        }

        if let channel = RemoteSSHChannelBroker.shared.channel(forSurfaceId: surfaceId) {
            let res = try await channel.uploadImage(
                data: data,
                preferredExtension: preferredExtension.isEmpty ? detectedExt : preferredExtension,
                timeoutPerChunk: timeout
            )
            return RemoteImageUploadResult(remotePath: res.remotePath, byteCount: res.byteCount)
        }

        throw RemoteImageUploadError.channelUnavailable
    }

    private static func remoteCdExpr(_ path: String) -> String {
        if path == "~" { return "\"$HOME\"" }
        if path.hasPrefix("~/") {
            return "\"$HOME\"/\(RemoteSSHExecutor.shellQuote(String(path.dropFirst(2))))"
        }
        return RemoteSSHExecutor.shellQuote(path)
    }
}

/// Task-local execution context allowing `ChangesSidebarModel`, `DiffReviewWindow`,
/// and `GitLogService` to transparently execute `git` over the active tab's SSH
/// ControlMaster socket without duplicating every Git command call site.
enum RemoteGitExecutionContext {
    @TaskLocal static var endpoint: RemoteWorkspaceEndpoint?

    private final class FallbackRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var endpointsByRoot: [String: RemoteWorkspaceEndpoint] = [:]

        func register(rootPath: String, endpoint: RemoteWorkspaceEndpoint) {
            lock.lock()
            endpointsByRoot[rootPath] = endpoint
            lock.unlock()
        }

        func lookup(cwd: String) -> RemoteWorkspaceEndpoint? {
            lock.lock()
            defer { lock.unlock() }
            if let exact = endpointsByRoot[cwd] { return exact }
            return endpointsByRoot.first(where: { cwd.hasPrefix($0.key + "/") })?.value
        }
    }

    private static let registry = FallbackRegistry()

    static func register(rootPath: String, endpoint: RemoteWorkspaceEndpoint) {
        registry.register(rootPath: rootPath, endpoint: endpoint)
    }

    static func activeEndpoint(forCwd cwd: String) -> RemoteWorkspaceEndpoint? {
        if let local = endpoint { return local }
        // Only consult fallback registry when `cwd` does not exist on local disk,
        // so a local Mac repo with the same path never gets misrouted to SSH.
        if !FileManager.default.fileExists(atPath: cwd) {
            return registry.lookup(cwd: cwd)
        }
        return nil
    }

    static func runGit(
        arguments: [String],
        cwd: String,
        endpoint: RemoteWorkspaceEndpoint,
        extraEnv: [String: String] = [:],
        maxStdoutBytes: Int? = nil,
        timeout: TimeInterval = 30
    ) -> RemoteSSHExecResult {
        if extraEnv.isEmpty,
           let channel = RemoteSSHChannelBroker.shared.channel(forSurfaceId: endpoint.surfaceId),
           let gitRes = channel.runGitSync(cwd: cwd, arguments: arguments, timeout: timeout) {
            let stdout: Data
            if let limit = maxStdoutBytes, gitRes.stdout.count > limit {
                stdout = gitRes.stdout.prefix(limit)
            } else {
                stdout = gitRes.stdout
            }
            return RemoteSSHExecResult(status: gitRes.status, stdout: stdout, stderr: gitRes.stderr)
        }
        guard let sock = endpoint.resolvedControlSocketPath else {
            return RemoteSSHExecResult(
                status: -1,
                stdout: Data(),
                stderr: Data("Remote SSH channel unavailable".utf8)
            )
        }
        var envTokens = [
            "GIT_OPTIONAL_LOCKS=0",
            "GIT_TERMINAL_PROMPT=0",
            "LC_ALL=C",
        ]
        for (key, value) in extraEnv {
            let safeKey = key.filter { $0.isLetter || $0.isNumber || $0 == "_" }
            guard !safeKey.isEmpty else { continue }
            envTokens.append("\(safeKey)=\(RemoteSSHExecutor.shellQuote(value))")
        }
        let quotedArgs = arguments.map(RemoteSSHExecutor.shellQuote).joined(separator: " ")
        let cwdExpr: String
        if cwd == "~" {
            cwdExpr = "\"$HOME\""
        } else if cwd.hasPrefix("~/") {
            cwdExpr = "\"$HOME\"/\(RemoteSSHExecutor.shellQuote(String(cwd.dropFirst(2))))"
        } else {
            cwdExpr = RemoteSSHExecutor.shellQuote(cwd)
        }
        let remoteCmd = "env \(envTokens.joined(separator: " ")) git -C \(cwdExpr) \(quotedArgs)"
        return RemoteSSHExecutor.runSync(
            controlSocketPath: sock,
            target: endpoint.sshTarget,
            port: endpoint.port,
            remoteCommand: remoteCmd,
            maxStdoutBytes: maxStdoutBytes,
            timeout: timeout
        )
    }
}
